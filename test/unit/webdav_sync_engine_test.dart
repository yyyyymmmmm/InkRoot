import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/models/webdav_config.dart';
import 'package:inkroot/services/database_service.dart';
import 'package:inkroot/services/webdav_service.dart';
import 'package:inkroot/services/webdav_sync_engine.dart';

Note _note(String id, {String? content}) {
  final now = DateTime(2026, 2, 3);
  return Note(id: id, content: content ?? 'hello', createdAt: now, updatedAt: now);
}

class _FakeDb implements DatabaseService {
  _FakeDb(this.notes);
  List<Note> notes;
  final saved = <Note>[];

  @override
  Future<List<Note>> getNotes() async => List.of(notes);

  @override
  Future<void> saveNote(Note note) async {
    saved.add(note);
    notes = [
      for (final n in notes)
        if (n.id != note.id) n,
      note,
    ];
  }

  @override
  Future<void> replaceAllNotes(List<Note> newNotes) async {
    notes = List.of(newNotes);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _FakeWebDav extends WebDavService {
  _FakeWebDav({this.downloadError, this.remoteContent, this.remoteExists});

  Object? downloadError;
  String? remoteContent;
  bool? remoteExists;
  final uploads = <String>[];
  final copies = <String>[];
  final events = <String>[];

  @override
  WebDavConfig? get config => const WebDavConfig(
        serverUrl: 'https://dav.example.com',
        username: 'alice',
        password: 'secret',
        syncPath: '/inkroot/',
        backupImages: false,
      );

  @override
  Future<String> downloadFile(String remotePath) async {
    final error = downloadError;
    if (error != null) {
      // ignore: only_throw_errors
      throw error;
    }
    return remoteContent ?? '';
  }

  @override
  Future<void> uploadFile(String remotePath, String content) async {
    uploads.add(remotePath);
    events.add('upload:$remotePath');
  }

  @override
  Future<void> uploadBinaryFile(String remotePath, List<int> bytes) async {
    uploads.add(remotePath);
    events.add('upload:$remotePath');
  }

  @override
  Future<bool> exists(String path) async =>
      remoteExists ?? (remoteContent != null && downloadError == null);

  @override
  Future<void> copyFile(
    String fromPath,
    String toPath, {
    bool overwrite = false,
  }) async {
    copies.add('$fromPath->$toPath');
    events.add('copy:$fromPath->$toPath');
  }

  @override
  Future<void> createFolder(String path) async {}
}

void main() {
  group('WebDavSyncEngine.sync 远程下载失败处理', () {
    test('远程 404 视为首次同步并上传', () async {
      final dav = _FakeWebDav(
        downloadError: const WebDavException(
          message: 'not found',
          statusCode: 404,
        ),
      );
      final engine = WebDavSyncEngine(dav, _FakeDb([_note('1')]));

      final stats = await engine.sync();

      expect(engine.status, SyncStatus.success);
      expect(stats.errors, 0);
      expect(dav.uploads, contains('/inkroot/notes.json'));
    });

    test('远程 401 中止同步且不覆盖远程', () async {
      final dav = _FakeWebDav(
        downloadError: const WebDavException(
          message: 'unauthorized',
          statusCode: 401,
        ),
      );
      final engine = WebDavSyncEngine(dav, _FakeDb([_note('1')]));

      await expectLater(engine.sync(), throwsA(isA<Object>()));
      expect(engine.status, SyncStatus.failed);
      expect(dav.uploads, isEmpty);
    });

    test('远程 JSON 损坏中止同步且不覆盖远程', () async {
      final dav = _FakeWebDav(remoteContent: 'not-json{{{');
      final engine = WebDavSyncEngine(dav, _FakeDb([_note('1')]));

      await expectLater(engine.sync(), throwsA(isA<Object>()));
      expect(engine.status, SyncStatus.failed);
      expect(dav.uploads, isEmpty);
    });

    test('远程 notes 字段缺失中止同步且不覆盖远程', () async {
      final dav = _FakeWebDav(
        remoteContent: jsonEncode({'version': '2.0'}),
      );
      final engine = WebDavSyncEngine(dav, _FakeDb([_note('1')]));

      await expectLater(engine.sync(), throwsA(isA<Object>()));
      expect(dav.uploads, isEmpty);
    });

    test('同步上传前轮换保留远程上一版 notes.json.bak', () async {
      final remote = jsonEncode({
        'version': '2.0',
        'notes': [_note('remote-1').toJson()],
      });
      final dav = _FakeWebDav(remoteContent: remote);
      final engine = WebDavSyncEngine(dav, _FakeDb([_note('1')]));

      await engine.sync();

      expect(
        dav.copies,
        contains('/inkroot/notes.json->/inkroot/notes.json.bak'),
      );
      final copyIndex = dav.events.indexWhere((e) => e.startsWith('copy:'));
      final uploadIndex =
          dav.events.indexOf('upload:/inkroot/notes.json');
      expect(copyIndex, greaterThanOrEqualTo(0));
      expect(copyIndex, lessThan(uploadIndex));
    });
  });

  group('WebDavSyncEngine.backup 空库护栏与轮换', () {
    test('本地为空且远程非空时中止备份且不覆盖', () async {
      final remote = jsonEncode({
        'version': '2.0',
        'notes': [_note('remote-1').toJson()],
      });
      final dav = _FakeWebDav(remoteContent: remote);
      final engine = WebDavSyncEngine(dav, _FakeDb([]));

      await expectLater(engine.backup(), throwsA(isA<Object>()));
      expect(engine.status, SyncStatus.failed);
      expect(dav.uploads, isEmpty);
    });

    test('本地为空且远程不存在时允许首次备份', () async {
      final dav = _FakeWebDav(
        downloadError: const WebDavException(
          message: 'not found',
          statusCode: 404,
        ),
        remoteExists: false,
      );
      final engine = WebDavSyncEngine(dav, _FakeDb([]));

      await engine.backup();

      expect(dav.uploads, contains('/inkroot/notes.json'));
    });

    test('备份上传前轮换保留远程上一版', () async {
      final remote = jsonEncode({
        'version': '2.0',
        'notes': [_note('remote-1').toJson()],
      });
      final dav = _FakeWebDav(remoteContent: remote);
      final engine = WebDavSyncEngine(dav, _FakeDb([_note('1')]));

      await engine.backup();

      expect(
        dav.copies,
        contains('/inkroot/notes.json->/inkroot/notes.json.bak'),
      );
    });
  });

  group('WebDavSyncEngine 资源路径安全', () {
    test('笔记内 file:///etc/passwd 图片被拒绝且不上传、状态为部分失败', () async {
      final dav = _FakeWebDav(
        downloadError: const WebDavException(
          message: 'not found',
          statusCode: 404,
        ),
      );
      // 打开图片备份的配置
      final engine = WebDavSyncEngine(
        _FakeWebDavWithImages(dav),
        _FakeDb([_note('1', content: '![x](file:///etc/passwd)')]),
      );

      final stats = await engine.sync();

      expect(stats.errors, greaterThan(0));
      expect(engine.status, SyncStatus.partial);
      expect(
        dav.uploads.where((p) => p.contains('resources/')),
        isEmpty,
      );
    });

    test('images/../../ 穿越路径被拒绝', () async {
      final dav = _FakeWebDav(
        downloadError: const WebDavException(
          message: 'not found',
          statusCode: 404,
        ),
      );
      final engine = WebDavSyncEngine(
        _FakeWebDavWithImages(dav),
        _FakeDb([_note('1', content: '![x](images/../../secret.txt)')]),
      );

      final stats = await engine.sync();

      expect(stats.errors, greaterThan(0));
      expect(
        dav.uploads.where((p) => p.contains('resources/')),
        isEmpty,
      );
    });
  });
}

/// 同 _FakeWebDav 但开启 backupImages，内部状态与被包装实例共享记录。
class _FakeWebDavWithImages extends WebDavService {
  _FakeWebDavWithImages(this._inner);
  final _FakeWebDav _inner;

  @override
  WebDavConfig? get config => const WebDavConfig(
        serverUrl: 'https://dav.example.com',
        username: 'alice',
        password: 'secret',
        syncPath: '/inkroot/',
      );

  @override
  Future<String> downloadFile(String remotePath) =>
      _inner.downloadFile(remotePath);

  @override
  Future<void> uploadFile(String remotePath, String content) =>
      _inner.uploadFile(remotePath, content);

  @override
  Future<void> uploadBinaryFile(String remotePath, List<int> bytes) =>
      _inner.uploadBinaryFile(remotePath, bytes);

  @override
  Future<bool> exists(String path) => _inner.exists(path);

  @override
  Future<void> copyFile(
    String fromPath,
    String toPath, {
    bool overwrite = false,
  }) =>
      _inner.copyFile(fromPath, toPath, overwrite: overwrite);

  @override
  Future<void> createFolder(String path) async {}
}
