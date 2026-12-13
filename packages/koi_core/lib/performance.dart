import 'dart:async';
import 'dart:collection';
import 'dart:math';

typedef PerfEvent = Map<String, Object>;
typedef PerfSender = Future<void> Function(List<PerfEvent> batch);

enum PerfMode { normal, burst, limited, recovering }

/// In-process measurements. No payloads, raw routes or synchronous disk writes.
final class PerfRecorder {
  PerfRecorder({this.slowMs = 200, int Function()? now}) : _now = now ?? _clock;

  static int _clock() => DateTime.now().millisecondsSinceEpoch;
  final int Function() _now;
  final double slowMs;
  final _random = Random();
  final _recent = Queue<PerfEvent>();
  final _details = Queue<PerfEvent>();
  final _pending = Queue<PerfEvent>();
  final _groups = <String, PerfEvent>{};
  final _stats = <String, Map<String, num>>{};
  final _span = RegExp(r'^[0-9a-f]{16}$');
  final _actions = RegExp(r'^[A-Za-z][A-Za-z0-9_.-]{0,63}$');
  final _trace = RegExp(r'^[a-f0-9]{32}$');
  int _total = 0, _merged = 0, _dropped = 0, _skipped = 0, _failures = 0;
  int _follow = 0, _quiet = 0, _streak = 0, _next = 0, _delay = 500;
  bool _sending = false, _pressure = false;
  PerfMode _mode = PerfMode.normal;
  PerfSender? _sender;

  void connect(PerfSender? sender) {
    _sender = sender;
    if (sender == null) _pending.clear();
  }

  String newTraceId() => List.generate(
    4,
    (_) => _random.nextInt(0x100000000).toRadixString(16).padLeft(8, '0'),
  ).join();

  Future<T> measure<T>(
    String action,
    Future<T> Function(Map<String, String> headers) body, {
    String? trace,
    String? parentSpan,
    int attempt = 1,
  }) async {
    final valid = trace != null && _trace.hasMatch(trace);
    final id = valid ? trace : newTraceId();
    final span = newTraceId().substring(0, 16);
    final ordinal = attempt >= 1 && attempt <= 999 ? attempt : 1;
    final watch = Stopwatch()..start();
    var failed = true;
    try {
      final value = await body({
        'X-Koi-Trace': id,
        'X-Koi-Parent': span,
        'X-Koi-Attempt': '$ordinal',
      });
      failed = false;
      return value;
    } finally {
      observe(
        action,
        watch.elapsedMicroseconds / 1000,
        trace: id,
        span: span,
        parentSpan: valid ? parentSpan : null,
        attempt: ordinal,
        failed: failed,
      );
    }
  }

  void setPressure(bool active) {
    _pressure = active;
    if (active) {
      _mode = PerfMode.limited;
      _quiet = 0;
    }
  }

  void _advance(bool bad) {
    _streak = bad ? _streak + 1 : 0;
    _quiet = _pressure || bad ? 0 : _quiet + 1;
    if (_pressure || _streak >= 32) {
      _mode = PerfMode.limited;
    } else if (_quiet >= 16) {
      _mode = PerfMode.normal;
    } else if (_quiet >= 8 && _mode != PerfMode.normal) {
      _mode = PerfMode.recovering;
    } else if (_streak >= 4 && _mode != PerfMode.limited) {
      _mode = PerfMode.burst;
    }
  }

  void observe(
    String action,
    double durationMs, {
    String? trace,
    String? span,
    String? parentSpan,
    int attempt = 1,
    bool failed = false,
    double? budgetMs,
    int? frame,
    int? startUs,
    int? buildUs,
    int? rasterUs,
  }) {
    if (!durationMs.isFinite || durationMs < 0) {
      _dropped++;
      return;
    }
    final key =
        _actions.hasMatch(action) &&
            (_stats.length < 63 || _stats.containsKey(action))
        ? action
        : 'other';
    final stats = _stats.putIfAbsent(
      key,
      () => {'total': 0, 'sumMs': 0, 'maxMs': 0, 'failed': 0, 'slow': 0},
    );
    if (buildUs != null && rasterUs != null) {
      stats['buildUs'] = (stats['buildUs'] ?? 0) + buildUs;
      stats['rasterUs'] = (stats['rasterUs'] ?? 0) + rasterUs;
      stats['maxBuildUs'] = max(stats['maxBuildUs'] ?? 0, buildUs);
      stats['maxRasterUs'] = max(stats['maxRasterUs'] ?? 0, rasterUs);
    }
    final slow = durationMs > (budgetMs ?? slowMs);
    stats['total'] = stats['total']! + 1;
    stats['sumMs'] = stats['sumMs']! + durationMs;
    stats['maxMs'] = max(stats['maxMs']!, durationMs);
    if (failed) stats['failed'] = stats['failed']! + 1;
    if (slow) stats['slow'] = stats['slow']! + 1;
    final row = Map<String, Object>.unmodifiable({
      'schema': 1,
      'action': key,
      'durationMs': durationMs,
      'atMs': _now(),
      'id': trace != null && _trace.hasMatch(trace) ? trace : newTraceId(),
      'span': span != null && _span.hasMatch(span)
          ? span
          : newTraceId().substring(0, 16),
      if (parentSpan != null &&
          _span.hasMatch(parentSpan) &&
          trace != null &&
          _trace.hasMatch(trace))
        'parentSpan': parentSpan,
      'attempt': attempt >= 1 && attempt <= 999 ? attempt : 1,
      'sampleReason': slow || failed
          ? 'incident'
          : _follow > 0
          ? 'context'
          : _total % 16 == 0
          ? 'periodic'
          : 'recent',
      'outcome': failed ? 'failed' : 'ok',
      'frame': ?frame,
      'startUs': ?startUs,
      'buildUs': ?buildUs,
      'rasterUs': ?rasterUs,
    });
    _total++;
    _advance(slow || failed);
    if (slow || failed) {
      _incident('$key.${row['outcome']}', row);
    } else if (_mode != PerfMode.limited && (_follow > 0 || _total % 16 == 1)) {
      _follow = max(_follow - 1, 0);
      _keep(row);
    } else {
      _skipped++;
    }
    if (_recent.length >= 8) _recent.removeFirst();
    _recent.add(row);
  }

  void _incident(String key, PerfEvent row) {
    final old = _groups[key];
    if (old == null) {
      if (_groups.length >= 64) {
        _groups.remove(_groups.keys.first);
        _dropped++;
      }
      _groups[key] = {'first': row, 'worst': row, 'total': 1};
    } else {
      final total = (old['total'] as int) + 1;
      old['total'] = total;
      if ((row['durationMs'] as double) >
          ((old['worst'] as PerfEvent)['durationMs'] as double)) {
        old['worst'] = row;
      }
      if (_mode != PerfMode.normal && total > 3 && total % 32 != 0) {
        _merged++;
        return;
      }
    }
    if (_mode != PerfMode.limited) {
      for (final before in _recent) {
        _keep(before);
      }
      _follow = 4;
    }
    _keep(row);
  }

  /// 仅提示有新样本，持久化不得劫持远端发送器。
  void Function()? onSample;

  void _keep(PerfEvent row) {
    if (_details.contains(row)) return;
    if (_details.length >= 128) {
      _details.removeFirst();
      _dropped++;
    }
    _details.add(row);
    try {
      onSample?.call();
    } catch (_) {
      _failures++;
    }
    if (_sender == null || _mode == PerfMode.limited) return;
    if (_pending.length >= 64) {
      _pending.removeFirst();
      _dropped++;
    }
    _pending.add(row);
    if (_pending.length >= 8 || row['outcome'] == 'failed') unawaited(flush());
  }

  Future<bool> flush() async {
    final send = _sender;
    if (send == null ||
        _sending ||
        _pending.isEmpty ||
        _mode == PerfMode.limited ||
        _now() < _next) {
      return false;
    }
    _sending = true;
    final batch = List<PerfEvent>.unmodifiable(_pending.take(16));
    for (var i = 0; i < batch.length; i++) {
      _pending.removeFirst();
    }
    try {
      await send(batch).timeout(const Duration(seconds: 2));
      _delay = 500;
      return true;
    } catch (_) {
      _failures++;
      if (identical(send, _sender)) {
        for (final row in batch.reversed) {
          _pending.addFirst(row);
        }
        while (_pending.length > 64) {
          _pending.removeLast();
          _dropped++;
        }
        _next = _now() + _delay;
        _delay = min(30000, _delay * 2);
      }
      return false;
    } finally {
      _sending = false;
    }
  }

  Map<String, Object> snapshot() => {
    'schema': 1,
    'mode': _mode.name,
    'total': _total,
    'merged': _merged,
    'dropped': _dropped,
    'skipped': _skipped,
    'failures': _failures,
    'pending': _pending.length,
    'counters': _stats.map((k, v) => MapEntry(k, Map<String, num>.of(v))),
    'groups': _groups.values.map(Map<String, Object>.of).toList(),
    'recent': _recent.toList(),
    'details': _details.toList(),
  };
}

/// A scoring interval in the engine's monotonic timestamp domain.
/// Drain delayed batches past the exclusive end before declaring coverage.
final class FrameWindow {
  FrameWindow(this.startUs);
  final int startUs;
  int? _endUs;
  int _latest = -1;
  int _count = 0, _unknown = 0, _buildSlow = 0, _rasterSlow = 0, _anySlow = 0;
  int _buildMax = 0, _rasterMax = 0;
  bool _invalid = false;
  Completer<void>? _drained;

  void add({
    required int start,
    required int build,
    required int raster,
    required double hz,
  }) {
    if (start < startUs) return;
    if (start <= _latest || build < 0 || raster < 0) {
      _invalid = true;
      return;
    }
    _latest = start;
    final end = _endUs;
    if (end != null && start >= end) {
      final barrier = _drained;
      if (barrier != null && !barrier.isCompleted) barrier.complete();
      return;
    }
    _count++;
    _buildMax = max(_buildMax, build);
    _rasterMax = max(_rasterMax, raster);
    if (hz <= 0 || !hz.isFinite) {
      _unknown++;
      return;
    }
    final budget = 1000000 / hz;
    if (build > budget) _buildSlow++;
    if (raster > budget) _rasterSlow++;
    if (max(build, raster) > budget) _anySlow++;
  }

  Future<Map<String, Object>> finish({
    required int endUs,
    required int expectedFrames,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (_endUs != null || endUs <= startUs || endUs <= _latest) {
      throw StateError('Invalid end timestamp or window already closed');
    }
    _endUs = endUs;
    final barrier = Completer<void>();
    _drained = barrier;
    var timedOut = false;
    await barrier.future.timeout(
      timeout,
      onTimeout: () {
        timedOut = true;
      },
    );
    final complete =
        !timedOut &&
        !_invalid &&
        _unknown == 0 &&
        _count > 0 &&
        _count == expectedFrames;
    return {
      'startUs': startUs,
      'endUs': endUs,
      'expected': expectedFrames,
      'observed': _count,
      'coverage': complete ? 'COMPLETE' : 'BLOCKED',
      'unknownBudget': _unknown,
      'drained': !timedOut,
      'invalid': _invalid,
      'maxBuildUs': _buildMax,
      'maxRasterUs': _rasterMax,
      'overBuild': _buildSlow,
      'overRaster': _rasterSlow,
      'overEither': _anySlow,
      if (complete) 'overBudgetRatio': _anySlow / _count,
    };
  }
}
