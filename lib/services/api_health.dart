import 'dart:async';
import 'dart:io';
import '../core/models.dart';
import 'iwof_api.dart';
import 'plus_api.dart';

class ApiHealthResult {
  const ApiHealthResult(this.title, this.state, this.detail);
  final String title, state, detail;
}

class ApiHealth {
  const ApiHealth(this.api);
  final IwofApi api;

  Future<List<ApiHealthResult>> run(String token,
      {String? region, void Function(ApiHealthResult)? onStep}) async {
    final output = <ApiHealthResult>[];
    final plus = PlusApi(api);
    final workerId = PlusApi.workerIdFromSession(token);
    String? courseId, sampleCity = region, sampleJob;
    var expired = false;

    void add(String name, String status, String detail) {
      final result = ApiHealthResult(name, status, detail);
      output.add(result);
      onStep?.call(result);
    }

    Future<bool> check(String name, Future<bool> Function() request) async {
      if (expired) {
        add(name, 'NÃO TESTADO', 'Renove a sessão para verificar');
        return false;
      }
      try {
        final hasData = await request();
        add(name, hasData ? 'OK' : 'VAZIO',
            hasData ? 'Resposta válida' : 'A consulta respondeu sem registros');
        return true;
      } on SessionExpired {
        expired = true;
        add(name, 'EXPIRADA', 'Sessão expirada; renove a sessão no app');
        return false;
      } on IwofAccessDenied {
        add(name, 'NEGADO', 'O iWof recusou esta consulta; a sessão foi mantida');
        return false;
      } on TimeoutException {
        add(name, 'FALHA', 'Tempo de resposta esgotado');
        return false;
      } on SocketException {
        add(name, 'FALHA', 'Sem conexão com o servidor');
        return false;
      } on FormatException {
        add(name, 'FALHA', 'Formato de resposta incompatível');
        return false;
      } catch (_) {
        add(name, 'FALHA', 'Consulta indisponível ou não compatível');
        return false;
      }
    }

    await check('Cidades', () async {
      final cities = await api.cities(token);
      if ((sampleCity == null || sampleCity!.isEmpty) && cities.isNotEmpty) {
        sampleCity = cities.first;
      }
      return cities.isNotEmpty;
    });
    if (sampleCity != null && sampleCity!.isNotEmpty) {
      await check('Vagas', () async {
        final page = await api.jobs(token, sampleCity!, 1);
        if (page.jobs.isNotEmpty) sampleJob = page.jobs.first.id;
        return page.jobs.isNotEmpty;
      });
    } else {
      add('Vagas', 'NÃO TESTADO', 'Nenhuma região disponível para testar');
    }
    if (sampleJob != null) {
      await check('Detalhe da vaga', () async {
        await api.detail(token, sampleJob!);
        return true;
      });
    } else {
      add('Detalhe da vaga', 'NÃO TESTADO', 'Nenhuma vaga retornada para testar');
    }
    await check('Agenda', () async {
      return (await api.workAgenda(token)).items.isNotEmpty;
    });
    await check('Histórico', () async {
      return (await api.workHistory(token)).items.isNotEmpty;
    });
    final hasCourses = await check('Cursos', () async {
      final page = await plus.courses(token);
      if (page.items.isNotEmpty) {
        courseId = page.items.first.id;
      }
      return page.items.isNotEmpty;
    });
    if (hasCourses && courseId != null && courseId!.isNotEmpty) {
      await check('Vídeos', () async {
        return (await plus.videos(token, courseId!)).isNotEmpty;
      });
      await check('Questões', () async {
        return (await plus.questions(token, courseId!)).isNotEmpty;
      });
    } else {
      add('Vídeos', 'NÃO TESTADO', 'Nenhum curso disponível para testar');
      add('Questões', 'NÃO TESTADO', 'Nenhum curso disponível para testar');
    }

    if (workerId == null) {
      for (final name in [
        'Perfil básico',
        'Extrato',
        'Cadastro',
        'Consulta de elegibilidade',
      ]) {
        add(name, 'NÃO TESTADO', 'Identificador ausente na sessão');
      }
    } else {
      await check('Perfil básico', () async {
        await plus.worker(token, workerId);
        return true;
      });
      await check('Extrato', () async {
        return (await plus.extract(token, workerId)).isNotEmpty;
      });
      await check('Cadastro', () async {
        await plus.registration(token, workerId);
        return true;
      });
      await check('Consulta de elegibilidade', () async {
        await plus.compliance(token, workerId);
        return true;
      });
    }
    return output;
  }

  static String report(List<ApiHealthResult> results) {
    final lines = [
      'IWOF PLUS - diagnóstico automático de leitura',
      'Sem nomes, valores, identificadores ou credenciais',
      for (final row in results)
        '${row.title}: ${row.state} - ${row.detail}',
    ];
    return lines.join('\n');
  }
}
