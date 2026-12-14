import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workbench_app/features/workspace/application/workspace_session.dart';

import 'long_document_editor_test.dart' as host;
import 'presentation_support.dart';

void main() {
  for (final length in [8192, 128000]) {
    for (final multiline in [false, true]) {
      testWidgets('组合输入取消与提交后回读全文，长度 $length，多行 $multiline', (tester) async {
        final text =
            (multiline ? '中文🦊e\u0301x\n' : '中文🦊e\u0301xx') * (length ~/ 8);
        expect(text.length, length);
        final (session, repo) = await host.openDocument(tester, text);
        await tester.showKeyboard(find.byKey(const ValueKey('editor-a')));
        final initial = host.field(tester).controller!.text;
        void input(String prefix, {bool composing = false}) {
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: '$prefix$initial',
              selection: TextSelection.collapsed(offset: prefix.length),
              composing: composing
                  ? TextRange(start: 0, end: prefix.length)
                  : TextRange.empty,
            ),
          );
        }

        input('shuru', composing: true);
        await tester.pump();
        expect(
          host.field(tester).controller!.value.composing,
          const TextRange(start: 0, end: 5),
        );
        input('');
        await tester.pump();
        expect(session.state.snapshot.documents.first.text, text);
        input('shuru', composing: true);
        await tester.pump();
        input('输入');
        await tester.pumpAndSettle();
        expect(session.state.snapshot.documents.first.text, '输入$text');
        expect(
          host.field(tester).controller!.value.composing.isCollapsed,
          isTrue,
        );
        expect((await host.finish(tester, session.save())).succeeded, isTrue);
        expect(repo.snapshot.documents.first.text, '输入$text');
        expect(repo.snapshot.documents.last.text, 'Unrelated content');
        await host.closeDocument(tester, session);
        final restored = WorkspaceSession(
          repository: repo,
          assetStore: MemoryAssetStore(),
          fileImportPort: CancelImport(),
        );
        await restored.initialize();
        expect(restored.state.snapshot.documents.first.text, '输入$text');
        expect(restored.state.snapshot.documents.first.dirty, isFalse);
        await host.finish(tester, restored.dispose());
      });
    }
  }
}
