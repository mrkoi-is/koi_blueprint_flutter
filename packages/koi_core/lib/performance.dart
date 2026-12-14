import 'dart:async';
import 'dart:collection';
import 'dart:math';

typedef PerfEvent = Map<String, Object>;
typedef PerfSender = Future<void> Function(List<PerfEvent> batch);

enum PerfMode { normal, burst, limited, recovering }

/// 最近八次仅保留标量。需要回看、采样或输出时才创建不可变事件和标识。
final class _Observation {
  _Observation(
    this.key,
    this.ms,
    this.at,
    this.trace,
    this.span,
    this.parent,
    this.attempt,
    this.reason,
    this.failed,
    this.frame,
    this.startUs,
    this.buildUs,
    this.rasterUs,
  );
  final String key, reason;
  final String? trace, span, parent;
  final double ms;
  final int at, attempt;
  final int? frame, startUs, buildUs, rasterUs;
  final bool failed;
  bool retained = false;
  PerfEvent? _event;
  PerfEvent event(PerfRecorder owner) =>
      _event ??= Map<String, Object>.unmodifiable({
        'schema': 1,
        'action': key,
        'durationMs': ms,
        'atMs': at,
        'id': trace ?? owner.newTraceId(),
        'span': span ?? owner._id(2),
        'parentSpan': ?parent,
        'attempt': attempt,
        'sampleReason': reason,
        'outcome': failed ? 'failed' : 'ok',
        'frame': ?frame,
        'startUs': ?startUs,
        'buildUs': ?buildUs,
        'rasterUs': ?rasterUs,
      });
}

/// In-process measurements. No payloads, raw routes or synchronous disk writes.
final class PerfRecorder {
  PerfRecorder({
    this.maxGroups = 64,
    this.slowMs = 200,
    int Function()? now,
    this.enabled = true,
  }) : assert(maxGroups >= 1 && maxGroups <= 64),
       _now = now ?? _clock,
       _ticks = now ?? _elapsed;

  final bool enabled;
  final int maxGroups;
  int _attempts = 0;
  static final _timer = Stopwatch()..start();
  static int _elapsed() => _timer.elapsedMilliseconds;
  final int Function() _ticks;
  bool get limited => _mode == PerfMode.limited;

  static int _clock() => DateTime.now().millisecondsSinceEpoch;
  final int Function() _now;
  final double slowMs;
  final _random = Random();
  final _recent = Queue<_Observation>();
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

  Timer? _retry;
  int _generation = 0;
  int _inFlight = 0;
  int _unconfirmed = 0;

  void connect(PerfSender? sender) {
    if (!enabled || identical(sender, _sender)) return;
    _generation++;
    _retry?.cancel();
    _retry = null;
    _next = 0;
    _delay = 500;
    _sender = sender;
    _attempts = 0;
    if (_sending) {
      _unconfirmed += _inFlight;
      _inFlight = 0;
      _sending = false;
    }
    if (sender == null) {
      _dropped += _pending.length;
      _pending.clear();
    } else {
      _schedule();
    }
  }

  void _schedule() {
    if (_retry != null ||
        _sender == null ||
        _sending ||
        _pending.isEmpty ||
        _mode == PerfMode.limited) {
      return;
    }
    final remaining = _next - _ticks();
    _retry = Timer(
      Duration(milliseconds: remaining > 0 ? min(remaining, 30000) : 1000),
      () {
        _retry = null;
        unawaited(flush());
      },
    );
  }

  String newTraceId() => _id(4);
  String _id(int parts) => List.generate(
    parts,
    (_) => _random.nextInt(0x100000000).toRadixString(16).padLeft(8, '0'),
  ).join();

  Future<T> measure<T>(
    String action,
    Future<T> Function(Map<String, String> headers) body, {
    String? trace,
    String? parentSpan,
    int attempt = 1,
    bool critical = false,
  }) async {
    final valid = trace != null && _trace.hasMatch(trace);
    final id = valid ? trace : newTraceId();
    final span = _id(2);
    final ordinal = attempt >= 1 && attempt <= 999 ? attempt : 1;
    final headers = {
      'X-Koi-Trace': id,
      'X-Koi-Parent': span,
      'X-Koi-Attempt': '$ordinal',
    };
    if (!enabled) return body(headers);
    final watch = Stopwatch()..start();
    var failed = true;
    try {
      final value = await body(headers);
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
        critical: critical,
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
    bool critical = false,
    bool failed = false,
    double? budgetMs,
    int? frame,
    int? startUs,
    int? buildUs,
    int? rasterUs,
  }) {
    if (!enabled) return;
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
    final validTrace = trace != null && _trace.hasMatch(trace) ? trace : null;
    final row = _Observation(
      key,
      durationMs,
      _now(),
      validTrace,
      span != null && _span.hasMatch(span) ? span : null,
      validTrace != null && parentSpan != null && _span.hasMatch(parentSpan)
          ? parentSpan
          : null,
      attempt >= 1 && attempt <= 999 ? attempt : 1,
      slow || failed
          ? 'incident'
          : _follow > 0
          ? 'context'
          : _total % 16 == 0
          ? 'periodic'
          : 'recent',
      failed,
      frame,
      startUs,
      buildUs,
      rasterUs,
    );
    _total++;
    final wasLimited = _mode == PerfMode.limited;
    _advance(slow || failed);
    if (slow || failed) {
      _incident('$key.${failed ? "failed" : "ok"}', row);
    } else if (critical ||
        (_mode != PerfMode.limited && (_follow > 0 || _total % 16 == 1))) {
      _follow = max(_follow - 1, 0);
      _keep(row);
    } else {
      _skipped++;
    }
    if (_recent.length >= 8) _recent.removeFirst();
    _recent.add(row);
    if (wasLimited) _schedule();
    try {
      onChange?.call();
    } catch (_) {
      _failures++;
    }
  }

  /// 每次基础统计变化仅通知一次，不增加明细抽样和上报量。
  void Function()? onChange;

  void _incident(String key, _Observation row) {
    final old = _groups[key];
    if (old == null) {
      if (_groups.length >= maxGroups.clamp(1, 64)) {
        _groups.remove(_groups.keys.first);
        _dropped++;
      }
      _groups[key] = {
        'first': row.event(this),
        'worst': row.event(this),
        'total': 1,
      };
    } else {
      final total = (old['total'] as int) + 1;
      old['total'] = total;
      if (row.ms > ((old['worst'] as PerfEvent)['durationMs'] as double)) {
        old['worst'] = row.event(this);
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

  void _keep(_Observation sample) {
    if (sample.retained) return;
    sample.retained = true;
    final row = sample.event(this);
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
    _schedule();
    if (_pending.length >= 8 || row['outcome'] == 'failed') unawaited(flush());
  }

  Future<bool> flush() async {
    final send = _sender;
    if (send == null ||
        _sending ||
        _pending.isEmpty ||
        _mode == PerfMode.limited) {
      return false;
    }
    if (_ticks() < _next) {
      _schedule();
      return false;
    }
    _retry?.cancel();
    _retry = null;
    final generation = _generation;
    _sending = true;
    final batch = List<PerfEvent>.unmodifiable(_pending.take(16));
    _inFlight = batch.length;
    for (var i = 0; i < batch.length; i++) {
      _pending.removeFirst();
    }
    try {
      await send(batch).timeout(const Duration(seconds: 2));
      if (generation != _generation) return false;
      _attempts = 0;
      _next = 0;
      _delay = 500;
      return true;
    } catch (error) {
      _failures++;
      if (generation == _generation) {
        if (error is TimeoutException) _unconfirmed += batch.length;
        if (++_attempts >= 3) {
          _dropped += batch.length;
          _attempts = 0;
          _next = _ticks() + 30000;
          return false;
        }
        for (final row in batch.reversed) {
          _pending.addFirst(row);
        }
        while (_pending.length > 64) {
          _pending.removeLast();
          _dropped++;
        }
        _next = _ticks() + _delay;
        _delay = min(30000, _delay * 2);
      }
      return false;
    } finally {
      if (generation == _generation) {
        _sending = false;
        _inFlight = 0;
        _schedule();
      }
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
    'unconfirmed': _unconfirmed,
    'pending': _pending.length,
    'counters': _stats.map((k, v) => MapEntry(k, Map<String, num>.of(v))),
    'groups': _groups.values.map(Map<String, Object>.of).toList(),
    'recent': _recent.map((row) => row.event(this)).toList(),
    'details': _details.toList(),
  };
}

/// 纯 Dart 帧计分入口。宿主仅负责传递引擎时钟、刷新率和请求尾帧。
final class FrameSession {
  FrameSession(this.recorder);
  final PerfRecorder recorder;
  FrameWindow? _window;
  void begin(int startUs) {
    if (!recorder.enabled || _window != null) {
      throw StateError('No recorder or another frame window is active');
    }
    _window = FrameWindow(startUs);
  }

  Future<Map<String, Object>> finish(
    int endUs,
    int expectedFrames,
    void Function() requestFrame,
  ) async {
    final active = _window;
    if (active == null) throw StateError('No active window');
    try {
      final result = active.finish(
        endUs: endUs,
        expectedFrames: expectedFrames,
      );
      requestFrame();
      return await result;
    } finally {
      if (identical(_window, active)) _window = null;
    }
  }

  void close() {
    _window?.abort();
    _window = null;
  }

  void record({
    required int start,
    required int build,
    required int raster,
    required double hz,
    required int frame,
  }) {
    if (!recorder.enabled) return;
    _window?.add(start: start, build: build, raster: raster, hz: hz);
    final classified = hz > 0 && hz.isFinite && build >= 0 && raster >= 0;
    recorder.observe(
      classified ? 'frame.render' : 'frame.unclassified',
      max(0, max(build, raster)) / 1000,
      frame: frame,
      startUs: start,
      buildUs: build,
      rasterUs: raster,
      budgetMs: classified ? 1000 / hz : double.infinity,
    );
  }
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
  bool _invalid = false, _aborted = false;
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

  /// 宿主卸载后，未收到尾帧的窗口必须立即阻塞，不等待超时。
  void abort() {
    _aborted = true;
    _invalid = true;
    final barrier = _drained;
    if (barrier != null && !barrier.isCompleted) barrier.complete();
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
      'drained': !timedOut && !_aborted,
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
