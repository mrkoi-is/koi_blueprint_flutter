import 'dart:async';
import 'dart:math';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:koi_core/performance.dart';
import 'package:koi_core/perf_history.dart';

import 'package:workbench_app/core/history_native.dart'
    if (dart.library.js_interop) 'package:workbench_app/core/history_web.dart';

/// Frame aggregates use engine timings, not the time the batch arrived.
final class AppPerformance with WidgetsBindingObserver {
  AppPerformance._();
  static final _owner = AppPerformance._();
  static final recorder = PerfRecorder();
  static final history = PerfHistory(recorder, AppHistoryStore());
  static FrameWindow? _activeWindow;

  static T measureSync<T>(String action, T Function() operation) {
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
    if (!_owner._attached || _activeWindow != null) {
      throw StateError('No host or another frame window is active');
    }
    _activeWindow = FrameWindow(startUs);
  }

  static Future<Map<String, Object>> endWindow(
    int endUs,
    int expectedFrames,
  ) async {
    final active = _activeWindow;
    if (active == null) throw StateError('No active window');
    try {
      final score = active.finish(endUs: endUs, expectedFrames: expectedFrames);
      WidgetsBinding.instance.scheduleFrame();
      return await score;
    } finally {
      if (identical(active, _activeWindow)) _activeWindow = null;
    }
  }

  bool _attached = false;
  Timer? _resume;
  int _generation = 0;
  static void install() {
    if (_owner._attached) return;
    _owner._attached = true;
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
    history.detach();
    unawaited(history.flush());
    _activeWindow = null;
    _owner._resume?.cancel();
    recorder.setPressure(false);
    WidgetsBinding.instance.removeTimingsCallback(_owner._frames);
    WidgetsBinding.instance.removeObserver(_owner);
    unawaited(recorder.flush());
  }

  void _frames(List<FrameTiming> timings) {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final hz = views.length == 1 ? views.first.display.refreshRate : 0.0;
    for (final frame in timings) {
      final ui = frame.buildDuration.inMicroseconds;
      final raster = frame.rasterDuration.inMicroseconds;
      _activeWindow?.add(
        start: frame.timestampInMicroseconds(FramePhase.buildStart),
        build: ui,
        raster: raster,
        hz: hz,
      );
      recorder.observe(
        hz > 0 ? 'frame.render' : 'frame.unclassified',
        max(ui, raster) / 1000,
        frame: frame.frameNumber,
        startUs: frame.timestampInMicroseconds(FramePhase.buildStart),
        buildUs: ui,
        rasterUs: raster,
        budgetMs: hz > 0 ? 1000 / hz : double.infinity,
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
    if (state == AppLifecycleState.paused) {
      unawaited(recorder.flush());
      unawaited(history.flush());
    }
  }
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
  final _active = <BuildContext, _ScrollRun>{};

  bool _record(ScrollNotification event) {
    final source = event.context;
    if (source == null) return false;
    if (event is ScrollStartNotification) {
      if (_active.length >= 16) _active.remove(_active.keys.first);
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
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        AppPerformance.recorder.observe(
          'scroll.firstFrameCallback',
          run.watch.elapsedMicroseconds / 1000,
          trace: run.trace,
        );
      });
    }
    if (event is ScrollEndNotification) {
      _active.remove(source);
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
  void dispose() {
    _active.clear();
    super.dispose();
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
