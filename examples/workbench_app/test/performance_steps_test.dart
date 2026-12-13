import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workbench_app/features/workspace/application/workspace_session.dart';
import 'package:workbench_app/features/workspace/domain/workspace_models.dart';
import 'package:workbench_app/features/workspace/presentation/providers/workspace_providers.dart';
import 'package:workbench_app/features/workspace/domain/workspace_ports.dart';

import 'presentation_support.dart';

class _Counter extends CustomPainter {
  final VoidCallback painted;
  _Counter(this.painted);
  @override
  void paint(Canvas canvas, Size size) => painted();
  @override
  bool shouldRepaint(_Counter oldDelegate) => true;
}

void main() {
  testWidgets('区分输入、派生、通知、构建和实际绘制。页面移除后允许会话继续', (tester) async {
    final db = MemoryStorage(
      const WorkspaceSnapshot(
        documents: [WorkspaceDocument(id: 'x', title: 'sample', text: 'start')],
        assets: [],
      ),
    );
    final picker = _Picker();
    final session = WorkspaceSession(
      repository: db.repository,
      assetStore: db.assetStore,
      fileImportPort: picker,
    );
    await session.initialize();
    final container = ProviderContainer(
      overrides: [workspaceSessionProvider.overrideWithValue(session)],
    );
    var events = 0,
        computed = 0,
        notified = 0,
        built = 0,
        painted = 0,
        work = 0;
    final stream = session.changes.listen((_) {
      events++;
    });
    final watch = Provider.autoDispose<int>((ref) {
      final items = ref.watch(visibleDocumentsProvider('needle'));
      computed++;
      final t = Stopwatch()..start();
      final result =
          items.value?.fold<int>(0, (sum, d) => sum + d.text.length) ?? 0;
      work += t.elapsedMicroseconds;
      return result;
    });
    final results = <Map<String, Object>>[];
    Map<String, int> stats() => {
      'session': events,
      'derived': computed,
      'notifications': notified,
      'builds': built,
      'paints': painted,
      'projectionUs': work,
    };
    Future<void> mount() async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Consumer(
              builder: (context, ref, _) {
                built++;
                ref.listen(watch, (previous, next) {
                  notified++;
                });
                final n = ref.watch(watch);
                return CustomPaint(
                  key: ValueKey(n),
                  foregroundPainter: _Counter(() {
                    painted++;
                  }),
                  child: const SizedBox.expand(),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await mount();
    for (final shape in ['small', 'long', 'manyLines', 'rapid']) {
      final before = stats();
      final text = switch (shape) {
        'long' => 'a' * 262144,
        'manyLines' => 'abc\n' * 65536,
        _ => 'ab',
      };
      final count = shape == 'rapid' ? 40 : 1;
      final endToEnd = Stopwatch()..start();
      for (var i = 0; i < count; i++) {
        session.editDocument('x', '$text-needle-$shape-$i');
      }
      await tester.pumpAndSettle();
      final after = stats();
      expect(
        container.read(watch),
        session.state.snapshot.documents.single.text.length,
      );
      expect(events, greaterThan(before['session']!));
      expect(painted, greaterThan(before['paints']!));
      results.add({
        'shape': shape,
        'edits': count,
        'bodyLength': text.length,
        'wallUs': endToEnd.elapsedMicroseconds,
        for (final k in after.keys) k: after[k]! - before[k]!,
      });
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    final hidden = stats();
    final pending = session.importFiles(ImportKind.text);
    await tester.pump();
    expect(picker.input.waiting, isTrue);
    picker.input.release.complete();
    var imported = false;
    pending.then((_) {
      imported = true;
    });
    for (var i = 0; i < 50 && !imported; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(imported, isTrue);
    expect(picker.input.closed, isTrue);
    expect(
      session.state.snapshot.documents.any((d) => d.text == 'z' * 512),
      isTrue,
    );
    final signals = events - hidden['session']!;
    expect(signals, lessThan(512));
    debugPrint('KOI_IMPORT chunks=512 signals=$signals');
    picker.input = _Chunks();
    final cancel = session.importFiles(ImportKind.text);
    await tester.pump();
    expect(picker.input.waiting, isTrue);
    final active = session.state.snapshot.jobs.firstWhere(
      (j) => j.status == JobStatus.running,
    );
    session.cancelJob(active.id);
    picker.input.release.complete();
    var done = false;
    cancel.then((_) {
      done = true;
    });
    for (var i = 0; i < 50 && !done; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(done, isTrue);
    expect(picker.input.closed, isTrue);
    expect(session.state.snapshot.documents.length, 2);
    expect(
      session.state.snapshot.jobs.firstWhere((j) => j.id == active.id).status,
      JobStatus.cancelled,
    );

    session.editDocument('x', 'needle-while-hidden');
    await tester.pumpAndSettle();
    expect(events, greaterThan(hidden['session']!));
    for (final k in ['derived', 'notifications', 'builds', 'paints']) {
      expect(stats()[k], hidden[k]);
    }
    await mount();
    expect(container.read(watch), 'needle-while-hidden'.length);
    await tester.pumpWidget(const SizedBox());
    var cancelled = false;
    stream.cancel().then((_) {
      cancelled = true;
    });
    container.dispose();
    var closed = false;
    final closing = session.dispose().then((_) => db.close()).then((_) {
      closed = true;
    });
    for (var i = 0; !closed && i < 40; i++) {
      await tester.pump();
    }
    expect(closed, isTrue);
    await closing;
    expect(db.closes, 1);
    expect(
      db.repository.snapshot.documents
          .firstWhere((item) => item.id == 'x')
          .text,
      'needle-while-hidden',
    );
    debugPrint('KOI_OBSERVATIONS ${jsonEncode(results)}');
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(cancelled, isTrue);
  });
}

final class _Picker implements FileImportPort {
  _Chunks input = _Chunks();
  @override
  Future<FileImportResult> select(ImportKind kind) async =>
      FilesSelected([input]);
}

final class _Chunks implements ImportSource {
  final release = Completer<void>();
  bool waiting = false, closed = false;
  @override
  String get name => 'probe.txt';
  @override
  int get byteLength => 512;
  @override
  Stream<List<int>> openRead() async* {
    waiting = true;
    await release.future;
    for (var i = 0; i < 512; i++) {
      yield const [122];
    }
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}
