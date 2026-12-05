// Incremental sync: upload + download + deletion reconciliation,
// archived filtering, server-time watermark, scope invalidation.
import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/services/database_service.dart';
import 'package:inkroot/services/incremental_sync_service.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FakeApi extends MemosApiServiceFixed {
  FakeApi(this.response)
      : super(baseUrl: 'http://192.168.1.100:5230', token: 'tok');

  Map<String, dynamic> response;

  @override
  Future<Map<String, dynamic>> getMemos({int pageSize = 1000}) async =>
      response;
}

Map<String, dynamic> memoJson({
  required String id,
  String content = 'server note',
  String state = 'NORMAL',
  required DateTime updatedAt,
}) =>
    {
      'name': 'memos/$id',
      'content': content,
      'creator': 'users/1',
      'createTime': updatedAt.toUtc().toIso8601String(),
      'updateTime': updatedAt.toUtc().toIso8601String(),
      'displayTime': updatedAt.toUtc().toIso8601String(),
      'state': state,
      'visibility': 'PRIVATE',
    };

Note localNote({
  required String id,
  bool isSynced = false,
  String creator = 'local',
  DateTime? updatedAt,
}) {
  final t = updatedAt ?? DateTime(2026, 1, 1);
  return Note(
    id: id,
    content: 'local $id',
    createdAt: t,
    updatedAt: t,
    creator: creator,
    isSynced: isSynced,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late DatabaseService databaseService;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: DatabaseService.schemaVersion,
        onCreate: (db, version) => DatabaseService.createSchema(db),
      ),
    );
    databaseService = DatabaseService.forTesting(db);
  });

  tearDown(() async => db.close());

  test('uploads unsynced, downloads new, deletes gone, skips archived',
      () async {
    await databaseService.saveNotes([
      localNote(id: 'local_1'),
      localNote(id: 'gone', isSynced: true, creator: 'users/1'),
      localNote(id: 'arch-me', isSynced: true, creator: 'users/1'),
    ]);
    final api = FakeApi({
      'memos': [
        memoJson(id: 'srv1', updatedAt: DateTime(2026, 2, 1)),
        memoJson(
          id: 'arch-me',
          state: 'ARCHIVED',
          updatedAt: DateTime(2026, 2, 1),
        ),
        memoJson(
          id: 'arch-new',
          state: 'ARCHIVED',
          updatedAt: DateTime(2026, 2, 1),
        ),
      ],
      'isComplete': true,
    });
    final uploaded = <String>[];
    final service = IncrementalSyncService(
      databaseService,
      api,
      accountCreator: 'users/1',
      uploadNote: (note) async {
        uploaded.add(note.id);
        await databaseService.updateNoteServerId(note.id, 'srv-uploaded');
      },
    );

    final result = await service.incrementalSync();

    expect(result.isSuccess, isTrue);
    expect(uploaded, ['local_1']);
    expect(result.uploadedNotes, 1);
    expect(result.newNotes, 1);
    final ids = (await databaseService.getNotes()).map((n) => n.id).toSet();
    // gone: deleted on server; arch-me: archived on server;
    // arch-new: never resurrected locally.
    expect(ids, {'srv-uploaded', 'srv1'});
  });

  test('upload failure is counted, local edit not overwritten', () async {
    await databaseService.saveNote(
      localNote(id: 'srv1', isSynced: false, creator: 'users/1'),
    );
    final api = FakeApi({
      'memos': [
        memoJson(
          id: 'srv1',
          content: 'server version',
          updatedAt: DateTime(2026, 3, 1),
        ),
      ],
      'isComplete': true,
    });
    final service = IncrementalSyncService(
      databaseService,
      api,
      accountCreator: 'users/1',
      uploadNote: (note) async => throw Exception('network down'),
    );

    final result = await service.incrementalSync();

    expect(result.isSuccess, isFalse);
    expect(result.failedCount, 1);
    final kept = await databaseService.getNoteById('srv1');
    expect(kept!.content, 'local srv1');
  });

  test('watermark is server time: old-but-new note still downloads',
      () async {
    final api = FakeApi({
      'memos': [
        memoJson(id: 'srv1', updatedAt: DateTime(2026, 2, 1)),
      ],
      'isComplete': true,
    });
    final service = IncrementalSyncService(
      databaseService,
      api,
      accountCreator: 'users/1',
      uploadNote: (note) async {},
    );
    await service.incrementalSync();

    // A note created on another device with an older timestamp than the
    // watermark must still arrive (it is new locally). With a device-time
    // watermark this was permanently skipped.
    api.response = {
      'memos': [
        memoJson(id: 'srv1', updatedAt: DateTime(2026, 2, 1)),
        memoJson(id: 'srv-old', updatedAt: DateTime(2025, 1, 1)),
      ],
      'isComplete': true,
    };
    final result = await service.incrementalSync();
    expect(result.newNotes, 1);
    expect(await databaseService.getNoteById('srv-old'), isNotNull);
  });

  test('empty remote keeps local synced notes and reports failure',
      () async {
    await databaseService.saveNote(
      localNote(id: 'srv1', isSynced: true, creator: 'users/1'),
    );
    final service = IncrementalSyncService(
      databaseService,
      FakeApi({'memos': <dynamic>[], 'isComplete': true}),
      accountCreator: 'users/1',
      uploadNote: (note) async {},
    );

    final result = await service.incrementalSync();

    expect(result.isSuccess, isFalse);
    expect(await databaseService.getNoteById('srv1'), isNotNull);
  });

  test('matchesScope detects server/token change', () {
    final service = IncrementalSyncService(
      databaseService,
      FakeApi({'memos': <dynamic>[], 'isComplete': true}),
    );
    expect(
      service.matchesScope(
        baseUrl: 'http://192.168.1.100:5230',
        token: 'tok',
      ),
      isTrue,
    );
    expect(
      service.matchesScope(baseUrl: 'http://other:5230', token: 'tok'),
      isFalse,
    );
    expect(
      service.matchesScope(
        baseUrl: 'http://192.168.1.100:5230',
        token: 'rotated',
      ),
      isFalse,
    );
  });
}
