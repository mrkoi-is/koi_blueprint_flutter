import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/perf_history.dart';
import 'package:koi_core/perf_budget.dart';
import 'package:koi_core/perf_recovery.dart';
import 'package:koi_core/performance.dart';

void main() {
  test('同一操作独立尝试、重复核对、账本有结果但诊断缺测、冲突隔离', () {
    final op = (operation: '1' * 32, attempt: 1),
        retry = (operation: '1' * 32, attempt: 2);
    final row = <String, Object>{
      'id': op.operation,
      'attempt': 1,
      'span': '2' * 16,
      'durationMs': 1,
    };
    final fact = (id: retry, result: PerfResult.success);
    final result = reconcilePerformance([row, row], [fact, fact]);
    expect(result, hasLength(2));
    expect(result.first.business, PerfResult.success);
    expect(result.first.missing, isTrue);
    expect(result.last.business, PerfResult.unknown);
    expect(result.last.stages, hasLength(1));
    expect(
      reconcilePerformance([
        row,
        {...row, 'durationMs': 2},
      ], []).single.business,
      PerfResult.conflict,
    );
    expect(
      reconcilePerformance([], [
        fact,
        (id: retry, result: PerfResult.failure),
      ]).single.business,
      PerfResult.conflict,
    );
    expect(
      () => reconcilePerformance([
        {...row, 'span': 'bad'},
      ], []),
      throwsFormatException,
    );
    expect(
      () => reconcilePerformance([
        {...row, 'id': 'bad'},
      ], []),
      throwsFormatException,
    );
  });
  test('滑动窗口跨秒与跨分钟，精确边界和时钟回退', () {
    final q = PerfBudget(60001)
      ..count(59999, 128 * 1024)
      ..count(2, 112 * 1024);
    expect(() => q.check(1), throwsA(isA<PerfBackoff>()));
    expect(() => q.count(60002, 0), throwsA(isA<PerfBackoff>()));
    final b = PerfBudget(60001)
      ..count(1, 240 * 1024)
      ..count(59001, 112 * 1024);
    b.check(128 * 1024);
    expect(() => b.check(128 * 1024 + 1), throwsFormatException);
    expect(
      () => (PerfBudget(1001)..count(999, 128 * 1024)).check(1),
      throwsA(isA<PerfBackoff>()),
    );
  });
  testWidgets('连续失败有限重试，超时保留未知投递', (tester) async {
    var clock = 0, calls = 0;
    final r = PerfRecorder(now: () => clock, maxGroups: 32);
    r.connect((batch) async {
      calls++;
      throw TimeoutException('late');
    });
    r.observe('task', 2, failed: true);
    await tester.pump();
    for (final ms in [500, 1000, 60000]) {
      clock += ms;
      await tester.pump(Duration(milliseconds: ms));
    }
    expect(calls, 3);
    expect(r.snapshot()['unconfirmed'], 3);
    expect(r.snapshot()['pending'], 0);
    expect(r.snapshot()['dropped'], 1);
    r.connect(null);
    for (var i = 0; i < 60; i++) {
      r.observe('u$i', 1, failed: true);
    }
    expect(r.snapshot()['groups'], hasLength(32));
  });
}
