import 'dart:async';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:koi_core/performance.dart';
import 'package:koi_core/perf_trace.dart';
import 'package:koi_core/perf_history.dart';

import 'package:workbench_app/core/history_native.dart'
    if (dart.library.js_interop) 'package:workbench_app/core/history_web.dart';

/// Frame aggregates use engine timings, not the time the batch arrived.
final class AppPerformance with WidgetsBindingObserver {
  AppPerformance._();
  static final _owner = AppPerformance._();
  static int _roots = 0;
  static const enabled = bool.fromEnvironment(
    'KOI_PERFORMANCE_ENABLED',
    defaultValue: true,
  );
  static final recorder = PerfRecorder(enabled: enabled, maxGroups: 32);
  static final store = AppHistoryStore();
  static final history = PerfHistory(recorder, store);
  static final _framesSession = FrameSession(recorder);

  static T measureSync<T>(String action, T Function() operation) {
    if (!enabled) return operation();
    final watch = Stopwatch()..start();
    var failed = true;
    try {
      final result = operation();
      failed = false;
      return result;
    } finally {
      recorder.observe(
        action,
        watch.elapsedMicroseconds / 1000,
        failed: failed,
      );
    }
  }

  static void beginWindow(int startUs) {
    if (!_owner._attached) throw StateError('No host');
    _framesSession.begin(startUs);
  }

  static Future<Map<String, Object>> endWindow(int endUs, int expectedFrames) =>
      _framesSession.finish(
        endUs,
        expectedFrames,
        WidgetsBinding.instance.scheduleFrame,
      );

  /// 可等待退出时只做有界本地排空。故障不得妨碍业务退出。
  static Future<bool> drain() async {
    if (!enabled || !_owner._attached) return true;
    return history.drain().timeout(
      const Duration(seconds: 2),
      onTimeout: () => false,
    );
  }

  bool _attached = false;
  Timer? _resume;
  int _generation = 0;
  static void install() {
    if (!enabled || _owner._attached) return;
    _owner._attached = true;
    PerfTrace.attach(recorder);
    history.attach();
    final binding = WidgetsBinding.instance;
    binding.addObserver(_owner);
    binding.addTimingsCallback(_owner._frames);
    final first = Stopwatch()..start();
    final current = ++_owner._generation;
    binding.addPostFrameCallback((_) {
      if (_owner._generation == current && _owner._attached) {
        recorder.observe(
          'startup.firstBuild',
          first.elapsedMicroseconds / 1000,
        );
      }
    });
  }

  static void dispose() {
    if (!_owner._attached) return;
    _owner._attached = false;
    PerfTrace.detach(recorder);
    history.detach();
    unawaited(history.drain());
    _framesSession.close();
    _owner._generation++;
    _owner._resume?.cancel();
    recorder.setPressure(false);
    WidgetsBinding.instance.removeTimingsCallback(_owner._frames);
    WidgetsBinding.instance.removeObserver(_owner);
    recorder.connect(null);
  }

  void _frames(List<FrameTiming> timings) {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final hz = views.length == 1 ? views.first.display.refreshRate : 0.0;
    for (final frame in timings) {
      _framesSession.record(
        start: frame.timestampInMicroseconds(FramePhase.buildStart),
        build: frame.buildDuration.inMicroseconds,
        raster: frame.rasterDuration.inMicroseconds,
        hz: hz,
        frame: frame.frameNumber,
      );
    }
  }

  @override
  void didHaveMemoryPressure() {
    recorder.setPressure(true);
    _resume?.cancel();
    _resume = Timer(
      const Duration(seconds: 15),
      () => recorder.setPressure(false),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    recorder.observe('lifecycle.${state.name}', 0);
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(recorder.flush());
      unawaited(history.drain());
    }
  }
}

/// 只有装配根拥有全局监听器。页面内的滚动探针不负责销毁全局资源。
class PerformanceRoot extends StatefulWidget {
  const PerformanceRoot({required this.child, super.key});
  final Widget child;
  @override
  State<PerformanceRoot> createState() => _PerformanceRootState();
}

class _PerformanceRootState extends State<PerformanceRoot> {
  @override
  void initState() {
    super.initState();
    AppPerformance._roots++;
    AppPerformance.install();
  }

  @override
  void dispose() {
    if (--AppPerformance._roots == 0) AppPerformance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppPerformance.enabled
      ? ScrollPerformance(child: widget.child)
      : widget.child;
}

/// Measures a framework update, not physical presentation on the display.
class ScrollPerformance extends StatefulWidget {
  const ScrollPerformance({required this.child, super.key});
  final Widget child;

  @override
  State<ScrollPerformance> createState() => _ScrollPerformanceState();
}

final class _ScrollRun {
  final watch = Stopwatch()..start();
  final trace = AppPerformance.recorder.newTraceId();
  bool moved = false;
}

class _ScrollPerformanceState extends State<ScrollPerformance> {
  // 异常移除而无 ScrollEnd 的列表不能被全局探针强引用。
  final _active = Expando<_ScrollRun>();

  bool _record(ScrollNotification event) {
    final source = event.context;
    if (!AppPerformance.enabled || source == null) return false;
    if (event is ScrollStartNotification) {
      _active[source] = _ScrollRun();
      return false;
    }
    final run = _active[source];
    if (run == null) return false;
    if (event is ScrollUpdateNotification &&
        !run.moved &&
        (event.scrollDelta ?? 0) != 0) {
      run.moved = true;
      AppPerformance.recorder.observe(
        'scroll.firstDelta',
        run.watch.elapsedMicroseconds / 1000,
        trace: run.trace,
      );
      final generation = AppPerformance._owner._generation;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !source.mounted ||
            generation != AppPerformance._owner._generation) {
          return;
        }
        AppPerformance.recorder.observe(
          'scroll.firstFrameCallback',
          run.watch.elapsedMicroseconds / 1000,
          trace: run.trace,
        );
      });
    }
    if (event is ScrollEndNotification) {
      _active[source] = null;
      AppPerformance.recorder.observe(
        run.moved ? 'scroll.end' : 'scroll.noMovement',
        run.watch.elapsedMicroseconds / 1000,
        trace: run.trace,
        budgetMs: double.infinity,
      );
    }
    return false;
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollNotification>(
        onNotification: _record,
        child: widget.child,
      );
}

/// 单独记录实际绘制调用，不将 Widget 构建次数当作绘制次数。
final class PerformancePaint extends SingleChildRenderObjectWidget {
  const PerformancePaint({super.key, required super.child});
  @override
  RenderProxyBox createRenderObject(BuildContext context) => _PaintProbe();
}

final class _PaintProbe extends RenderProxyBox {
  @override
  void paint(PaintingContext context, Offset offset) {
    AppPerformance.measureSync(
      'sidebar.paint',
      () => super.paint(context, offset),
    );
  }
}
