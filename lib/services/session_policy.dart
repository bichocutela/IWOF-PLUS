import 'dart:convert';

/// Unverified local metadata only. Never extends the bearer token's lifetime
/// or treats its claims as proof of server authorization.
Map<String, dynamic>? sessionClaims(String token) {
  final parts = token.split('.');
  if (parts.length != 3) return null;
  try {
    final value = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    return value is Map<String, dynamic> ? value : null;
  } on FormatException {
    return null;
  }
}

bool sessionHasExpired(String token, {DateTime? now}) {
  final exp = sessionClaims(token)?['exp'];
  if (exp is! num || !exp.isFinite || exp <= 0) return false;
  final current = (now ?? DateTime.now()).millisecondsSinceEpoch / 1000;
  return current >= exp;
}

enum AuthFailure { sessionExpired, accessDenied, loginRejected }

AuthFailure? classifyAuthFailure({
  required int status,
  required bool authenticated,
  Object? body,
}) {
  final text = <String>[];
  final codes = <String>{};
  void check(Object? value) {
    if (value is String) {
      text.add(value.toLowerCase());
    } else if (value is Map) {
      for (final key in ['message', 'error', 'detail']) {
        final message = value[key];
        if (message is String) text.add(message.toLowerCase());
      }
      final extensions = value['extensions'];
      for (final code in [
        value['code'],
        if (extensions is Map) extensions['code'],
      ]) {
        if (code is String) codes.add(code.toUpperCase());
      }
    }
  }

  if ((status == 200 || status == 401 || status == 403) &&
      body is Map && body['errors'] is List) {
    for (final error in body['errors'] as List) {
      check(error);
    }
  }
  if (status == 401 || status == 403) {
    check(body);
  }
  final forbidden = codes.any(
    const {'FORBIDDEN', 'ACCESS_DENIED', 'ACCOUNT_SUSPENDED'}.contains,
  ) || text.any((message) => RegExp(
    r'conta\s+suspens[ao]|account\s+suspended|forbidden|acesso\s+negado|access\s+denied|sem\s+permiss[aã]o',
  ).hasMatch(message));
  final expired = codes.any(
    const {'UNAUTHENTICATED', 'TOKEN_EXPIRED', 'JWT_EXPIRED', 'INVALID_TOKEN'}.contains,
  ) || text.any((message) => RegExp(
    r'unauthenticated|not\s+authenticated|n[aã]o\s+autenticad[oa]|(?:(?:token|jwt|sess[aã]o|session).{0,40}(?:expir|inv[aá]lid))|(?:expir.{0,20}(?:token|jwt|session|sess[aã]o))',
  ).hasMatch(message));
  if (authenticated) {
    if (expired) return AuthFailure.sessionExpired;
    if (forbidden || status == 403) return AuthFailure.accessDenied;
    if (status == 401) return AuthFailure.sessionExpired;
  } else {
    if (status == 401) return AuthFailure.loginRejected;
    if (forbidden || status == 403) return AuthFailure.accessDenied;
  }
  return null;
}
