import 'dart:convert';
import 'package:http/http.dart' as http;
import '../core/models.dart';
import '../core/work_models.dart';
import 'session_policy.dart';

class IwofApi {
  IwofApi({
    http.Client? client,
    this.onSessionExpired,
    this.sessionRequiresSignIn,
  }) : _client = client ?? http.Client();
  final void Function(String token)? onSessionExpired;
  final bool Function(String token)? sessionRequiresSignIn;
  final http.Client _client;
  static final endpoint = Uri.parse(
    'https://59pcbz0e53.execute-api.us-east-1.amazonaws.com/production/graphql',
  );
  static const jobFields =
      '''id job { name } store { name address coordinates image company { image } }
    job_store { value percentage } start_at finish_at''';
  Never _expire(String token) {
    onSessionExpired?.call(token);
    throw const SessionExpired();
  }

  void checkSession(String? token) {
    if (token != null &&
        (sessionHasExpired(token) || sessionRequiresSignIn?.call(token) == true)) {
      _expire(token);
    }
  }

  /// Centralizes authentication classification for ordinary and multipart API calls.
  void checkAuthResponse(int status, Object? body, {String? token}) {
    switch (classifyAuthFailure(status: status, authenticated: token != null, body: body)) {
      case AuthFailure.sessionExpired:
        _expire(token!);
      case AuthFailure.accessDenied:
        throw const IwofAccessDenied();
      case AuthFailure.loginRejected:
        throw const FormatException('Não foi possível entrar. Confira o telefone e a senha.');
      case null:
        return;
    }
  }

  Future<Map<String, dynamic>> query(
    String query, {
    Map<String, dynamic>? variables,
    String? token,
  }) async {
    checkSession(token);
    final response = await _client
        .post(
          endpoint,
          headers: {
            'Content-Type': 'application/json',
            'x-iwof-platform': 'android',
            'x-iwof-app-version': '2.3.14',
            if (token != null) 'authorization': 'Bearer $token',
          },
          body: jsonEncode({'query': query, 'variables': variables ?? {}}),
        )
        .timeout(const Duration(seconds: 30));
    if (response.statusCode == 401 || response.statusCode == 403) {
      Object? body;
      try {
        body = jsonDecode(response.body);
      } on FormatException {
        body = response.body;
      }
      checkAuthResponse(response.statusCode, body, token: token);
    }
    if (response.statusCode != 200) {
      throw Exception(
        'O serviço de vagas está indisponível (${response.statusCode}).',
      );
    }
    final body = jsonDecode(response.body);
    if (body is! Map<String, dynamic>) {
      throw const FormatException('Resposta inválida do iWof.');
    }
    checkAuthResponse(response.statusCode, body, token: token);
    final errors = body['errors'];
    if (errors is List && errors.isNotEmpty) {
      final first = errors.first;
      final message = first is Map ? first['message'] : null;
      throw Exception(message is String ? message : 'O iWof não concluiu a consulta.');
    }
    return body['data'] as Map<String, dynamic>? ?? {};
  }

  Future<String> login(String phone, String password) async {
    final data = await query(
      'query LoginWorker(\$login: String!, \$password: String!) { loginWorker(login: \$login, password: \$password) }',
      variables: {'login': formatPhone(phone), 'password': password},
    );
    final token = data['loginWorker'];
    if (token is! String || token.isEmpty) {
      throw Exception('Não foi possível iniciar a sessão.');
    }
    return token;
  }

  Future<void> sendPasswordResetCode(String email) async {
    const source = r'''
      mutation SendCodeToResetPasswordByPhone(
        $email: String!,
        $channel: PasswordResetChannel
      ) {
        sendCodeToResetPasswordByPhone(email: $email, channel: $channel)
      }
    ''';
    final data = await query(source, variables: {'email': email, 'channel': null});
    final result = data['sendCodeToResetPasswordByPhone'];
    if (result == null || result == false) {
      throw const FormatException('O iWof não confirmou o envio do código.');
    }
  }

  Future<void> resetWorkerPassword({
    required String email,
    required String code,
    required String newPassword,
  }) async {
    const source = r'''
      mutation WorkerResetPassword(
        $check_code: String!,
        $email: String!,
        $newPassword: String!,
        $channel: PasswordResetChannel
      ) {
        workerResetPassword(
          check_code: $check_code,
          email: $email,
          newPassword: $newPassword,
          channel: $channel
        )
      }
    ''';
    final data = await query(source, variables: {
      'check_code': code,
      'email': email,
      'newPassword': newPassword,
      'channel': null,
    });
    final result = data['workerResetPassword'];
    if (result == null || result == false) {
      throw const FormatException('O iWof não confirmou a redefinição.');
    }
  }

  Future<List<String>> cities(String token) async {
    final data = await query('{ citiesOperation { city } }', token: token);
    final rows = data['citiesOperation'];
    if (rows is! List) {
      throw const FormatException('O iWof não retornou uma lista de cidades válida.');
    }
    final result = <String>{};
    for (final row in rows) {
      final city = row is Map ? row['city'] : null;
      if (city is! String || city.trim().isEmpty) {
        throw const FormatException('O iWof retornou uma cidade inválida.');
      }
      result.add(city.trim());
    }
    return result.toList()..sort();
  }

  Future<JobPage> jobs(String token, String city, int page) async {
    // JSON quoting escapes city text without interpolating raw user input into GraphQL.
    final data = await query(
      '{ workerRequestsNewApp(page: $page, status: "NOVO", address: {city: ${jsonEncode(city)}}) { totalResults requests { $jobFields } } }',
      token: token,
    );
    final result = data['workerRequestsNewApp'];
    final count = result is Map ? result['totalResults'] : null;
    final rows = result is Map ? result['requests'] : null;
    if (count is! int || count < 0 || rows is! List) {
      throw const FormatException('O iWof não retornou uma lista de vagas válida.');
    }
    final jobs = <Job>[];
    for (final row in rows) {
      final id = row is Map ? row['id'] : null;
      if ((id is! int && id is! String) || id.toString().trim().isEmpty) {
        throw const FormatException('O iWof retornou uma vaga sem identificador.');
      }
      jobs.add(Job.fromJson(Map<String, dynamic>.from(row as Map)));
    }
    return JobPage(count, jobs);
  }

  Future<List<Job>> allJobs(String token, String city) async {
    final collected = <String, Job>{};
    for (var page = 1; page <= 250; page++) {
      final result = await jobs(token, city, page);
      final previousCount = collected.length;
      for (final job in result.jobs) {
        collected[job.id] = job;
      }
      if (collected.length >= result.total) return collected.values.toList();
      if (result.jobs.isEmpty || previousCount == collected.length) {
        throw Exception(
          'A consulta ficou incompleta. A verificação será repetida.',
        );
      }
    }
    throw Exception(
      'A consulta excedeu o limite de segurança. Nenhum aviso foi confirmado.',
    );
  }

  Future<Job> detail(String token, String id) async {
    final data = await query(
      '{ request(id: ${jsonEncode(id)}) { $jobFields job_store { description epi look_for value percentage } } }',
      token: token,
    );
    if (data['request'] == null) {
      throw Exception('Essa vaga não está mais disponível.');
    }
    return Job.fromJson({
      'id': id,
      ...Map<String, dynamic>.from(data['request']),
    });
  }

  /// Original iWof 2.3.14 AcceptRequest mutation. Only call after an
  /// explicit user confirmation and never from refresh/background jobs.
  Future<void> acceptJob(String token, String requestId, {String? workerId}) async {
    if (requestId.trim().isEmpty) {
      throw const FormatException('Vaga sem identificador.');
    }
    const operation = r'''
      mutation AcceptRequest($request_id: ID!, $worker_id: ID) {
        acceptRequest(request_id: $request_id, worker_id: $worker_id)
      }
    ''';
    try {
      final response = await query(
        operation,
        token: token,
        variables: {'request_id': requestId, 'worker_id': workerId},
      );
      if (response['acceptRequest'] == true) return;
      throw const FormatException('O iWof não confirmou o agendamento.');
    } catch (error) {
      // A response may be lost after the server commits. Verify the existing
      // agenda once; never repeat the mutation or infer success from absence.
      try {
        final agenda = await workAgenda(token);
        if (agenda.items.any((item) => item.id == requestId &&
            const {'AGENDADO', 'AGUARDANDO LIBERAR', 'EM ANDAMENTO'}
                .contains(item.status.toUpperCase().trim()))) return;
      } catch (_) {
        // Preserve the original error when verification is unavailable.
      }
      Error.throwWithStackTrace(error, StackTrace.current);
    }
  }

  /// Original iWof 2.3.14 DeleteRequest mutation. Never cancel a service
  /// solely because a user opens its details.
  Future<void> changeWorkProgress(String token, String requestId, {required bool finish}) async {
    if (requestId.trim().isEmpty) {
      throw const FormatException('Trabalho sem identificador.');
    }
    const start = r'''
      mutation StartWork($id: ID!) { result: startRequest(request_id: $id) }
    ''';
    const end = r'''
      mutation FinishWork($id: ID!) { result: finishRequest(request_id: $id) }
    ''';
    final data = await query(finish ? end : start,
        token: token, variables: {'id': requestId});
    if (data['result'] == null || data['result'] == false) {
      throw const FormatException('O iWof não confirmou a alteração.');
    }
  }

  Future<void> cancelWork(String token, String requestId,
      {String? reason}) async {
    if (requestId.trim().isEmpty) {
      throw const FormatException('Agendamento sem identificador.');
    }
    const operation = r'''
      mutation DeleteRequest($id: ID!, $reason: String) {
        deleteRequest(id: $id, reason: $reason)
      }
    ''';
    final response = await query(
      operation,
      token: token,
      variables: {'id': requestId, 'reason': reason},
    );
    if (response['deleteRequest'] == null ||
        response['deleteRequest'] == false) {
      throw const FormatException('O iWof não confirmou o cancelamento.');
    }
  }

  // Read-only contracts recovered from the original iWof 2.3.14 application.
  // No mutations, automatic scheduling or cancellation are performed.
  Future<WorkCollection> workAgenda(String token) => _workRequests(
    token,
    WorkKind.agenda,
  );

  Future<WorkCollection> workHistory(String token) => _workRequests(
    token,
    WorkKind.history,
  );

  Future<WorkCollection> _workRequests(String token, WorkKind kind) async {
    const agendaQuery = '''
    {
      workerRequests(status: ["AGENDADO", "AGUARDANDO LIBERAR", "EM ANDAMENTO"]) {
        totalResults
        requests {
          id
          is_cancellable
          job { name }
          store { name image company { image } }
          job_store { value percentage }
          requestWorker { status }
          request_workers
          start_at
          finish_at
        }
      }
    }
    ''';
    const historyQuery = '''
    {
      workerRequests(status: ["EM REVISÃO", "FINALIZADO", "CANCELADO"]) {
        totalResults
        requests {
          id
          job { name }
          store { name image company { image } }
          job_store { value percentage }
          requestWorker { paid_value status }
          request_workers
          status
          start_at
          finish_at
        }
      }
    }
    ''';
    final data = await query(
      kind == WorkKind.agenda ? agendaQuery : historyQuery,
      token: token,
    );
    final result = data['workerRequests'];
    if (result is! Map ||
        result['totalResults'] is! num ||
        result['requests'] is! List) {
      throw const FormatException('Consulta de trabalhos incompleta.');
    }
    final total = (result['totalResults'] as num).toInt();
    final requests = result['requests'] as List;
    if (total < 0) {
      throw const FormatException('Total de trabalhos inválido.');
    }
    final items = requests
        .map((e) => WorkItem.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    items.sort((a, b) {
      if (a.start == null) return b.start == null ? 0 : 1;
      if (b.start == null) return -1;
      return kind == WorkKind.agenda
          ? a.start!.compareTo(b.start!)
          : b.start!.compareTo(a.start!);
    });
    return WorkCollection(total, items);
  }
}
