import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/performance.dart';
import 'package:koi_core/perf_history.dart';
import 'package:workbench_app/core/history_native.dart';

void main() {
  test('离线快照可由新实例打开，写失败保留此前提交且不影响记录', () async {
    final dir = await Directory.systemTemp.createTemp('perf-history-');
    addTearDown(() => dir.delete(recursive: true));
    final rec = PerfRecorder();
    final history = PerfHistory(rec, AppHistoryStore(dir))..attach();
    rec.observe('test', 7, failed: true);
    expect(await history.flush(), isTrue);
    history.detach();
    final next = PerfHistory(PerfRecorder(), AppHistoryStore(dir));
    expect((await next.previous())?['total'], 1);
    final wrong = Directory.fromUri(dir.uri.resolve('not-a-folder'));
    await File(wrong.path).writeAsString('untouched');
    final fail = PerfHistory(rec, AppHistoryStore(wrong))..attach();
    rec.observe('test', 8, failed: true);
    expect(await fail.flush(), isFalse);
    expect(fail.failures, 1);
    expect((await next.previous())?['total'], 1);
    expect(rec.snapshot()['total'], 2);
    expect(await File(wrong.path).readAsString(), 'untouched');
    fail.detach();
  });
}
