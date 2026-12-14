import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:starter_app/core/history_native.dart';

void main() {
  test('同进程并发写入分别保留，超预算的下一份不覆盖历史', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final a = AppHistoryStore(dir);
    final b = AppHistoryStore(dir);
    await Future.wait([a.replace('a' * 50000), b.replace('b' * 50000)]);
    expect(await b.read(), anyOf('a' * 50000, 'b' * 50000));
    await expectLater(a.replace('c' * 50000), throwsA(isA<Exception>()));
    expect(await a.read(), isNot(startsWith('c')));
  });
}
