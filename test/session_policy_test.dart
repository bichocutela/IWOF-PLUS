import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:iwof_plus/core/models.dart';
import 'package:iwof_plus/services/iwof_api.dart';
import 'package:iwof_plus/services/session_policy.dart';

String tokenWithExpiration(int expiration) =>
    'header.${base64Url.encode(utf8.encode(jsonEncode({'exp': expiration})))}.signature';

void main() {
  test('confirmed expiry uses the professional message, not a permission denial', () {
    expect(const SessionExpired().toString(), 'Sessão Expirada: Faça login novamente.');
    expect(const IwofAccessDenied().toString(), isNot(contains('Sessão Expirada')));
  });
  test('local expiry is a hint for stopping requests, never a renewal', () {
    final token = tokenWithExpiration(1800000000);
    expect(sessionHasExpired(token, now: DateTime.fromMillisecondsSinceEpoch(1799999999000)), isFalse);
    expect(sessionHasExpired(token, now: DateTime.fromMillisecondsSinceEpoch(1800000000000)), isTrue);
    expect(sessionHasExpired('opaque-session'), isFalse);
  });
  test('protected 401 or explicit expiry asks to reconnect, even on 403', () async {
    final responses = [
      http.Response('Unauthorized', 401),
      http.Response('{"message":"The JWT token has expired"}', 403),
      http.Response('{"errors":[{"message":"Authentication required","extensions":{"code":"UNAUTHENTICATED"}}]}', 200),
    ];
    final expired = <String>[];
    final api = IwofApi(
      client: MockClient((_) async => responses.removeAt(0)),
      onSessionExpired: expired.add,
    );
    for (var i = 0; i < 3; i++) {
      await expectLater(api.cities('current-session'), throwsA(isA<SessionExpired>()));
    }
    expect(expired, List.filled(3, 'current-session'));
  });
  test('actual denial and unauthenticated sign-in failure do not expire the current session', () async {
    final expired = <String>[];
    final api = IwofApi(
      client: MockClient((request) async =>
          request.headers['authorization'] == null
          ? http.Response('Unauthorized', 401)
          : http.Response('{"message":"Acesso negado"}', 403)),
      onSessionExpired: expired.add,
    );
    await expectLater(api.cities('current-session'), throwsA(isA<IwofAccessDenied>()));
    await expectLater(api.login('84912345678', 'fake-test-password'), throwsFormatException);
    expect(expired, isEmpty);
  });
  test('job detail uses the expiry message without disguising permission errors', () async {
    final expired = <String>[];
    final responses = [
      http.Response('{"errors":[{"message":"Token expired","extensions":{"code":"UNAUTHENTICATED"}}]}', 200),
      http.Response('{"errors":[{"message":"Acesso negado!","extensions":{"code":"FORBIDDEN"}}]}', 200),
    ];
    final api = IwofApi(
      client: MockClient((_) async => responses.removeAt(0)),
      onSessionExpired: expired.add,
    );
    await expectLater(
      api.detail('old-session', 'job'),
      throwsA(isA<SessionExpired>()),
    );
    await expectLater(
      api.detail('valid-session', 'job'),
      throwsA(isA<IwofAccessDenied>()),
    );
    expect(expired, ['old-session']);
  });
  test('known stale JWT never reaches the network', () async {
    final token = tokenWithExpiration(100);
    final expired = <String>[];
    final api = IwofApi(
      client: MockClient((_) async => throw StateError('Unexpected network call')),
      onSessionExpired: expired.add,
    );
    await expectLater(api.cities(token), throwsA(isA<SessionExpired>()));
    expect(expired, [token]);
  });
  test('missing job or city payload is not a successful empty response', () async {
    final api = IwofApi(
      client: MockClient((_) async => http.Response('{"data":{}}', 200)),
    );
    await expectLater(api.cities('session'), throwsFormatException);
    await expectLater(api.jobs('session', 'Natal', 1), throwsFormatException);
  });
}
