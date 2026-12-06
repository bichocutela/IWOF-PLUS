import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:iwof_plus/core/app_controller.dart';
import 'package:iwof_plus/core/models.dart';
import 'package:iwof_plus/main.dart';

void main() {
  testWidgets('expired session keeps the shell and offers reconnection without logout', (tester) async {
    final claims = base64Url.encode(utf8.encode('{"exp":1,"worker_id":"test"}'));
    final controller = AppController()
      ..initialized = true
      ..token = 'header.$claims.signature'
      ..region = 'Natal'
      ..regions = ['Natal']
      ..saved = [
        Job(
          id: 'saved', title: 'Vaga salva', store: 'Teste', address: '',
          start: null, finish: null,
        ),
      ];
    await tester.pumpWidget(IwofPlusApp(controller: controller));
    expect(find.textContaining('Sua sessão no iWof expirou'), findsOneWidget);
    expect(controller.hasSession, isTrue);
    expect(controller.canQuery, isFalse);
    expect(controller.saved.single.id, 'saved');
    await tester.tap(find.text('Renovar sessão'));
    await tester.pumpAndSettle();
    expect(find.textContaining('mesma conta iWof'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(controller.region, 'Natal');
    expect(controller.saved.single.id, 'saved');
    expect(controller.hasSession, isTrue);
    expect(tester.takeException(), isNull);
  });
}
