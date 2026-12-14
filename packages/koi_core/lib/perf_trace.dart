import 'dart:async';

import 'package:koi_core/performance.dart';

/// 同一异步业务链继承上下文，禁止把未校验的业务标识写入事件。
final class PerfTrace {
  PerfTrace._();
  static PerfRecorder? _recorder;
  static final _zoneKey = Object();

  static void attach(PerfRecorder recorder) {
    if (recorder.enabled) _recorder = recorder;
  }

  static void detach(PerfRecorder recorder) {
    if (identical(recorder, _recorder)) _recorder = null;
  }

  static Future<T> run<T>(
    String action,
    Future<T> Function() call, {
    String? operation,
    int? attempt,
  }) {
    final recorder = _recorder;
    if (recorder == null) return call();
    final parent = Zone.current[_zoneKey] as Map<String, String>?;
    final nested = operation == null || operation == parent?['X-Koi-Trace'];
    return recorder.measure<T>(
      action,
      (headers) => runZoned(call, zoneValues: {_zoneKey: headers}),
      trace: operation ?? parent?['X-Koi-Trace'],
      parentSpan: nested && parent != null ? parent['X-Koi-Parent'] : null,
      attempt:
          attempt ??
          (nested && parent != null ? int.parse(parent['X-Koi-Attempt']!) : 1),
      critical: true,
    );
  }
}
