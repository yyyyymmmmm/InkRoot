// Database hardening: idempotent migration, downgrade safety,
// pre-migration backup, reminder FK migration, import counts,
// LIKE escaping, orderBy whitelist, deletion reconciliation guards.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/services/database_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Note makeNote({
  required String id,
  String content = 'hello',
  bool isSynced = false,
  String creator = 'local',
  String rowStatus = 'NORMAL',
  List<String> tags = const [],
}) {
  final now = DateTime(2026, 1, 1);
  return Note(
    id: id,
    content: content,
    createdAt: now,
    updatedAt: now,
    creator: creator,
    isSynced: isSynced,
    rowStatus: rowStatus,
    tags: tags,
  );
}

Future<Database> openDb({bool foreignKeys = true}) async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  return databaseFactory.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: DatabaseService.schemaVersion,
      onConfigure: foreignKeys
          ? (db) => db.execute('PRAGMA foreign_keys = ON')
          : null,
      onCreate: (db, version) => DatabaseService.createSchema(db),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('migration', () {
    test('upgradeSchema is idempotent and preserves data', () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final db = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute('''
              CREATE TABLE notes(
                id TEXT PRIMARY KEY,
                content TEXT NOT NULL,
                createdAt TEXT NOT NULL,
                updatedAt TEXT NOT NULL
              )
            ''');
            await db.insert('notes', {
              'id': 'old1',
              'content': 'legacy',
              'createdAt': '2025-01-01T00:00:00.000',
              'updatedAt': '2025-01-01T00:00:00.000',
            });
          },
        ),
      );

      // Run the full upgrade twice: second run must not throw
      // duplicate-column (partially applied migration recovery).
      await DatabaseService.upgradeSchema(db, oldVersion: 1, newVersion: 8);
      await DatabaseService.upgradeSchema(db, oldVersion: 1, newVersion: 8);
      await DatabaseService.upgradeSchema(db, oldVersion: 8, newVersion: 8);

      final cols = await db
          .rawQuery('PRAGMA table_info(notes)')
          .then((r) => r.map((e) => e['name']).toSet());
      expect(
        cols,
        containsAll([
          'is_synced',
          'visibility',
          'rowStatus',
          'annotations',
          'last_sync_time',
        ]),
      );
      final rows = await db.query('notes');
      expect(rows.single['content'], 'legacy');
      await db.close();
    });

    test('downgradeSchema keeps data and tables', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      await service.saveNote(makeNote(id: 'keep', isSynced: true));

      await DatabaseService.downgradeSchema(db, oldVersion: 8, newVersion: 5);

      expect((await service.getNotes()).single.id, 'keep');
      await db.close();
    });

    test('backupDatabaseFileIfNeeded copies only when upgrading', () async {
      final dir = await Directory.systemTemp.createTemp('inkroot_db_test');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/notes.db';
      await File(path).writeAsString('db-bytes');

      expect(
        await DatabaseService.backupDatabaseFileIfNeeded(
          path,
          currentVersion: 8,
          targetVersion: 8,
        ),
        isNull,
      );
      final backup = await DatabaseService.backupDatabaseFileIfNeeded(
        path,
        currentVersion: 5,
        targetVersion: 8,
      );
      expect(backup, '$path.v5.bak');
      expect(await File(backup!).readAsString(), 'db-bytes');
    });
  });

  group('updateNoteServerId', () {
    test('moves reminders with the note under FK enforcement', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      await service.saveNote(makeNote(id: 'local_1'));
      await db.insert('reminder_notifications', {
        'id': 'r1',
        'note_id': 'local_1',
        'note_title': 't',
        'note_content': 'c',
        'reminder_time': '2026-01-02T00:00:00.000',
        'triggered_at': '2026-01-02T00:00:00.000',
      });

      await service.updateNoteServerId('local_1', 'srv-abc');

      expect(await service.getNoteById('local_1'), isNull);
      final moved = await service.getNoteById('srv-abc');
      expect(moved, isNotNull);
      expect(moved!.isSynced, isTrue);
      final reminders = await db.query('reminder_notifications');
      expect(reminders.single['note_id'], 'srv-abc');
      await db.close();
    });
  });

  group('deleteSyncedNotesNotIn guards', () {
    test('empty remote deletes nothing by default', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      await service.saveNote(
        makeNote(id: 'srv1', isSynced: true, creator: 'users/1'),
      );
      expect(await service.deleteSyncedNotesNotIn([]), 0);
      expect(await service.getNotesCount(), 1);
      await db.close();
    });

    test('account scope protects other account, archived exempt', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      await service.saveNotes([
        makeNote(id: 'mine-gone', isSynced: true, creator: 'users/1'),
        makeNote(id: 'theirs', isSynced: true, creator: 'users/2'),
        makeNote(
          id: 'archived',
          isSynced: true,
          creator: 'users/1',
          rowStatus: 'ARCHIVED',
        ),
        makeNote(id: 'local-draft', creator: 'users/1'),
      ]);

      final deleted = await service.deleteSyncedNotesNotIn(
        ['someone-else'],
        accountCreator: 'users/1',
      );

      expect(deleted, 1);
      final ids = (await service.getNotes()).map((n) => n.id).toSet();
      expect(ids, {'theirs', 'archived', 'local-draft'});
      await db.close();
    });

    test('more than 999 server ids does not throw', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      await service.saveNotes(
        List.generate(
          1200,
          (i) => makeNote(id: 'srv$i', isSynced: true, creator: 'users/1'),
        ),
      );
      final keep = List.generate(1100, (i) => 'srv$i');
      final deleted = await service.deleteSyncedNotesNotIn(
        keep,
        accountCreator: 'users/1',
      );
      expect(deleted, 100);
      expect(await service.getNotesCount(), 1100);
      await db.close();
    });
  });

  group('import counts', () {
    test('mixed good/bad/skipped JSON reports three numbers', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      await service.saveNote(makeNote(id: 'exist1', content: 'old'));

      final payload = jsonEncode({
        'notes': [
          makeNote(id: 'new1', content: 'fresh').toJson(),
          makeNote(id: 'exist1', content: 'dup').toJson(),
          {'content': 'no id here'},
          'not-a-map',
        ],
      });
      final result = await service.importNotesFromJsonWithReport(
        payload,
        asNewNotes: false,
        overwriteExisting: false,
      );

      expect(result.imported, 1);
      expect(result.skipped, 1);
      expect(result.failed, 2);
      expect(result.total, 4);
      await db.close();
    });

    test('asNewNotes ids are unique uuids, no overwrite collisions',
        () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      final payload = jsonEncode({
        'notes': List.generate(
          50,
          (i) => makeNote(id: 'same', content: 'n$i').toJson(),
        ),
      });
      final result = await service.importNotesFromJsonWithReport(payload);
      expect(result.imported, 50);
      final ids = (await service.getNotes()).map((n) => n.id).toSet();
      expect(ids.length, 50);
      expect(ids.every((id) => id.startsWith('local_')), isTrue);
      await db.close();
    });
  });

  group('query safety', () {
    test('searching % does not match everything', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      await service.saveNotes([
        makeNote(id: 'a', content: '100% sure'),
        makeNote(id: 'b', content: 'plain text'),
        makeNote(id: 'c', content: 'under_score'),
      ]);
      expect(
        (await service.searchNotes('%')).map((n) => n.id),
        ['a'],
      );
      expect(
        (await service.searchNotes('_')).map((n) => n.id),
        ['c'],
      );
      await db.close();
    });

    test('getNotesPaged orderBy whitelist sorts both ways', () async {
      final db = await openDb();
      final service = DatabaseService.forTesting(db);
      final base = DateTime(2026, 1, 1);
      await service.saveNotes([
        Note(
          id: 'old',
          content: 'old',
          createdAt: base,
          updatedAt: base,
        ),
        Note(
          id: 'new',
          content: 'new',
          createdAt: base.add(const Duration(days: 1)),
          updatedAt: base.add(const Duration(days: 1)),
        ),
      ]);
      final desc = await service.getNotesPaged();
      expect(desc.first.id, 'new');
      final asc = await service.getNotesPaged(
        orderBy: NotesOrderBy.createdAtAsc,
      );
      expect(asc.first.id, 'old');
      await db.close();
    });
  });
}
