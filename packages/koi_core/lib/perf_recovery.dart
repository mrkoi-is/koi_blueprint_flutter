import 'package:koi_core/performance.dart';

/// 仅关联宿主已确认的操作和尝试，不依据墙钟时间推断因果。
typedef PerfIdentity = ({String operation, int attempt});

enum PerfResult { success, failure, unknown, conflict }

typedef PerfEvidence = ({
  PerfIdentity id,
  PerfResult business,
  List<PerfEvent> stages,
  bool missing,
});

/// 业务提供只读投影，允许账本比诊断更完整。输入限制为当前查询页。
List<PerfEvidence> reconcilePerformance(
  Iterable<PerfEvent> samples,
  Iterable<({PerfIdentity id, PerfResult result})> facts,
) {
  final rows = <PerfIdentity, Map<String, PerfEvent>>{};
  final results = <PerfIdentity, PerfResult>{};
  final trace = RegExp(r'^[0-9a-f]{32}$');
  final span = RegExp(r'^[0-9a-f]{16}$');
  void check(PerfIdentity key) {
    if (!trace.hasMatch(key.operation) ||
        key.attempt < 1 ||
        key.attempt > 999) {
      throw const FormatException('invalid operation');
    }
  }

  for (final fact in facts) {
    check(fact.id);
    final prior = results[fact.id];
    results[fact.id] = prior == null || prior == fact.result
        ? fact.result
        : PerfResult.conflict;
  }
  for (final event in samples) {
    final key = (
      operation: event['id']! as String,
      attempt: event['attempt']! as int,
    );
    check(key);
    final stage = event['span']! as String;
    if (!span.hasMatch(stage)) throw const FormatException('invalid span');
    final stages = rows.putIfAbsent(key, () => {});
    final prior = stages[stage];
    if (prior != null &&
        (prior.length != event.length ||
            !event.entries.every((v) => prior[v.key] == v.value))) {
      results[key] = PerfResult.conflict;
    } else {
      stages[stage] = event;
    }
  }
  return [
    for (final key in {...results.keys, ...rows.keys})
      (
        id: key,
        business: results[key] ?? PerfResult.unknown,
        stages: List<PerfEvent>.unmodifiable(
          rows[key]?.values ?? const <PerfEvent>[],
        ),
        missing: !rows.containsKey(key) || results[key] == PerfResult.conflict,
      ),
  ];
}
