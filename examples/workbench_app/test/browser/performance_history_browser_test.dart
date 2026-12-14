@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/perf_history.dart';
import 'package:koi_core/performance.dart';
import 'package:workbench_app/core/history_web.dart';

void main() {
  test('IndexedDB 可由新实例读取完整事件，损坏的记录不能充当成功历史', () async {
    final storage = AppHistoryStore();
    final recorder = PerfRecorder();
    final history = PerfHistory(recorder, storage)..attach();
    addTearDown(history.detach);
    final id = recorder.newTraceId();
    expect(id, matches(RegExp(r'^[a-f0-9]{32}$')));
    recorder.observe('offline', 12, trace: id, failed: true);
    expect(await history.flush(), isTrue);
    final next = PerfHistory(PerfRecorder(), AppHistoryStore());
    final snapshot = await next.previous();
    final event = (snapshot!['details'] as List).single as Map;
    expect(event['id'], id);
    expect(event['outcome'], 'failed');
    final valid = await storage.read();
    try {
      await storage.replace('{"schema":0}');
      await expectLater(next.previous(), throwsFormatException);
    } finally {
      await storage.replace(valid!);
    }
    expect((await next.previous())?['total'], 1);
  });
}
