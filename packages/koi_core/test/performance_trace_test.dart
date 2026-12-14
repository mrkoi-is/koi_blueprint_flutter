import 'package:flutter_test/flutter_test.dart';
import 'package:koi_core/performance.dart';
import 'package:koi_core/perf_trace.dart';

void main() {
  test('同一操作跨异步上下文，显式新操作切断父子关联，关闭后只调用原业务', () async {
    final recorder = PerfRecorder();
    PerfTrace.attach(recorder);
    addTearDown(() => PerfTrace.detach(recorder));
    final id = '1' * 32;
    final value = await PerfTrace.run(
      'request',
      () async {
        await Future<void>.delayed(Duration.zero);
        await PerfTrace.run('standalone', () async {}, operation: '2' * 32);
        return PerfTrace.run('database', () async => 42);
      },
      operation: id,
      attempt: 2,
    );
    expect(value, 42);
    final rows = recorder.snapshot()['details'] as List;
    expect(rows, hasLength(3));
    expect(rows.first['parentSpan'], isNull);
    expect(rows[1]['parentSpan'], rows.last['span']);
    expect(rows[1]['id'], id);
    expect(rows[1]['attempt'], 2);
    PerfTrace.detach(recorder);
    expect(await PerfTrace.run('disabled', () async => 7), 7);
    expect(recorder.snapshot()['total'], 3);
  });
}
