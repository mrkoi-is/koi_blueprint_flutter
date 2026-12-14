import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:workbench_app/features/workspace/data/workspace_storage_native.dart';
import 'package:workbench_app/features/workspace/domain/workspace_models.dart';

/// 同一真实目录对照新实例首读和后续读取，未清空系统文件缓存。
void main() {
  test('等长长文本提交前中断和新实例回读', () async {
    final records = <Map<String, Object>>[];
    final root = await Directory.systemTemp.createTemp('koi-readback-');
    try {
      for (final length in [8192, 128000]) {
        for (final multiline in [false, true]) {
          final path = '${root.path}/$length-$multiline';
          final text =
              (multiline ? '中文🦊e\u0301x\n' : '中文🦊e\u0301xx') * (length ~/ 8);
          expect(text.length, length);
          final original = WorkspaceSnapshot(
            documents: [
              WorkspaceDocument(id: 'a', title: '编辑中', text: text),
              WorkspaceDocument(id: 'b', title: '未编辑', text: '保留'),
            ],
          );
          final modified = original.copyWith(
            revision: 1,
            documents: [
              original.documents.first.copyWith(text: '输入$text'),
              original.documents.last,
            ],
          );
          var stop = false;
          final writer = NativeWorkspaceStorage(
            path,
            beforeSnapshotCommit: () {
              if (stop) throw const FileSystemException('模拟提交前异常');
            },
          );
          final before = ProcessInfo.currentRss;
          await writer.initialize();
          try {
            await writer.save(original, expectedVersion: 0);
            stop = true;
            await expectLater(
              writer.save(modified, expectedVersion: 1),
              throwsA(isA<FileSystemException>()),
            );
          } finally {
            await writer.close();
          }
          final restored = NativeWorkspaceStorage(path);
          await restored.initialize();
          try {
            expect(await restored.load(), original);
            expect(restored.persistedVersion, 1);
            await restored.save(modified, expectedVersion: 1);
          } finally {
            await restored.close();
          }
          final watch = Stopwatch()..start();
          final reader = NativeWorkspaceStorage(path);
          await reader.initialize();
          final openUs = watch.elapsedMicroseconds;
          final reads = <int>[];
          try {
            for (var i = 0; i < 6; i++) {
              watch.reset();
              final snapshot = await reader.load();
              reads.add(watch.elapsedMicroseconds);
              expect(snapshot, modified);
              expect(reader.persistedVersion, 2);
            }
          } finally {
            await reader.close();
          }
          records.add({
            'utf16Units': length,
            'multiline': multiline,
            'fileBytes': await File('$path/workspace.json').length(),
            'openUs': openUs,
            'firstLoadUs': reads.first,
            'repeatLoadUs': reads.skip(1).toList(),
            'rssBeforeBytes': before,
            'rssAfterBytes': ProcessInfo.currentRss,
            'processHighWaterBytes': ProcessInfo.maxRss,
            'originalAfterFailure': true,
            'verifiedLoads': reads.length,
          });
        }
      }
      final out = File('build/perf/document-readback.json');
      await out.parent.create(recursive: true);
      await out.writeAsString(
        jsonEncode({
          'scope': 'Flutter VM，真实文件。高水位为进程累计值。未清除系统缓存。',
          'records': records,
        }),
      );
    } finally {
      await root.delete(recursive: true);
    }
  });
}
