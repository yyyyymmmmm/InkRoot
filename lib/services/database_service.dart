import 'dart:convert'; // Added for jsonEncode and jsonDecode
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:inkroot/config/app_config.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

/// Whitelisted sort orders for paged queries. A raw orderBy string is a
/// SQL injection surface, so callers pick from this enum only.
enum NotesOrderBy {
  createdAtDesc('createdAt DESC'),
  createdAtAsc('createdAt ASC'),
  updatedAtDesc('updatedAt DESC'),
  updatedAtAsc('updatedAt ASC');

  const NotesOrderBy(this.sql);
  final String sql;
}

/// Import outcome counts: imported / failed (unparseable or write error)
/// / skipped (already exists and overwrite was off). Partial imports must
/// never be reported as a single success number.
class ImportResult {
  const ImportResult({
    required this.imported,
    required this.failed,
    required this.skipped,
  });

  final int imported;
  final int failed;
  final int skipped;

  int get total => imported + failed + skipped;

  @override
  String toString() =>
      'ImportResult(imported: $imported, failed: $failed, skipped: $skipped)';
}

class DatabaseService {
  factory DatabaseService() => _instance;

  DatabaseService._internal();

  /// Test seam: wraps an already-open [Database] (e.g. in-memory ffi)
  /// instead of the on-device singleton database.
  @visibleForTesting
  DatabaseService.forTesting(Database database) : _testDatabase = database;

  static final DatabaseService _instance = DatabaseService._internal();
  static Database? _database;
  static bool _ffiInitialized = false;
  Database? _testDatabase;

  Future<Database> get database async {
    final testDatabase = _testDatabase;
    if (testDatabase != null) {
      return testDatabase;
    }
    if (_database != null) {
      return _database!;
    }
    _database = await _initDatabase();
    return _database!;
  }

  // 初始化数据库
  Future<Database> _initDatabase() async {
    if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
      if (!_ffiInitialized) {
        sqfliteFfiInit();
        _ffiInitialized = true;
      }
      databaseFactory = databaseFactoryFfi;
    }

    final dbPath = !kIsWeb && (Platform.isWindows || Platform.isLinux)
        ? await _desktopDatabaseDirectory()
        : await getDatabasesPath();
    final path = join(dbPath, AppConfig.databaseName);

    await _backupBeforeMigration(path);

    return openDatabase(
      path,
      version: schemaVersion,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: (Database db, int version) => createSchema(db),
      onUpgrade: (db, oldVersion, newVersion) =>
          upgradeSchema(db, oldVersion: oldVersion, newVersion: newVersion),
      // Downgrading (older build opening a newer DB) must not wipe data:
      // extra columns are harmless to older code, so just ensure the
      // tables it expects still exist.
      onDowngrade: (db, oldVersion, newVersion) =>
          downgradeSchema(db, oldVersion: oldVersion, newVersion: newVersion),
    );
  }

  /// Copies the DB file aside before a schema upgrade so a bad migration
  /// is recoverable. Best-effort: backup failure never blocks startup.
  Future<void> _backupBeforeMigration(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) {
        return;
      }
      final probe = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      final int currentVersion;
      try {
        currentVersion = await probe.getVersion();
      } finally {
        await probe.close();
      }
      await backupDatabaseFileIfNeeded(
        path,
        currentVersion: currentVersion,
        targetVersion: schemaVersion,
      );
    } on Object catch (e) {
      debugPrint('DatabaseService: pre-migration backup skipped: $e');
    }
  }

  /// File-level backup used before migration. Returns the backup path,
  /// or null when no backup was needed/possible.
  @visibleForTesting
  static Future<String?> backupDatabaseFileIfNeeded(
    String path, {
    required int currentVersion,
    required int targetVersion,
  }) async {
    if (currentVersion <= 0 || currentVersion >= targetVersion) {
      return null;
    }
    final file = File(path);
    if (!await file.exists()) {
      return null;
    }
    final backupPath = '$path.v$currentVersion.bak';
    await file.copy(backupPath);
    return backupPath;
  }

  Future<String> _desktopDatabaseDirectory() async {
    final supportDirectory = await getApplicationSupportDirectory();
    final databaseDirectory =
        Directory(join(supportDirectory.path, 'databases'));
    if (!await databaseDirectory.exists()) {
      await databaseDirectory.create(recursive: true);
    }
    return databaseDirectory.path;
  }

  static const int schemaVersion = AppConfig.databaseVersion;

  /// Creates all tables/indexes for the latest schema.
  static Future<void> createSchema(Database db) async {
    // notes
    await db.execute('''
      CREATE TABLE IF NOT EXISTS notes(
        id TEXT PRIMARY KEY,
        content TEXT NOT NULL,
        createdAt TEXT NOT NULL,
        updatedAt TEXT NOT NULL,
        displayTime TEXT,
        tags TEXT,
        creator TEXT,
        is_synced INTEGER DEFAULT 0,
        isPinned INTEGER DEFAULT 0,
        visibility TEXT DEFAULT 'PRIVATE',
        rowStatus TEXT DEFAULT 'NORMAL',
        resourceList TEXT DEFAULT '[]',
        relations TEXT DEFAULT '[]',
        annotations TEXT DEFAULT '[]',
        reminder_time TEXT,
        last_sync_time TEXT
      )
    ''');

    // reminder_notifications
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reminder_notifications(
        id TEXT PRIMARY KEY,
        note_id TEXT NOT NULL,
        note_title TEXT NOT NULL,
        note_content TEXT NOT NULL,
        reminder_time TEXT NOT NULL,
        triggered_at TEXT NOT NULL,
        is_read INTEGER DEFAULT 0,
        is_clicked INTEGER DEFAULT 0,
        FOREIGN KEY (note_id) REFERENCES notes (id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_reminder_triggered_at ON reminder_notifications(triggered_at)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_reminder_note_id ON reminder_notifications(note_id)
    ''');
  }

  /// Upgrades an existing DB to the latest schema.
  ///
  /// Idempotent: every column add is guarded by PRAGMA table_info, so
  /// re-running (partially applied migration, restored backup, version
  /// skew) never throws "duplicate column" and bricks startup.
  static Future<void> upgradeSchema(
    Database db, {
    required int oldVersion,
    required int newVersion,
  }) async {
    if (!await _tableExists(db, 'notes')) {
      await createSchema(db);
      return;
    }
    // Column -> definition, in the order versions introduced them.
    const columns = <String, String>{
      'is_synced': 'INTEGER DEFAULT 0',
      'isPinned': 'INTEGER DEFAULT 0',
      'visibility': "TEXT DEFAULT 'PRIVATE'",
      'resourceList': "TEXT DEFAULT '[]'",
      'relations': "TEXT DEFAULT '[]'",
      'reminder_time': 'TEXT',
      'rowStatus': "TEXT DEFAULT 'NORMAL'",
      'last_sync_time': 'TEXT',
      'annotations': "TEXT DEFAULT '[]'",
      'displayTime': 'TEXT',
      'tags': 'TEXT',
      'creator': 'TEXT',
    };
    final existing = await _columnNames(db, 'notes');
    for (final entry in columns.entries) {
      if (!existing.contains(entry.key)) {
        await db.execute(
          'ALTER TABLE notes ADD COLUMN ${entry.key} ${entry.value}',
        );
      }
    }
    await _ensureReminderTable(db);
  }

  /// Downgrade path: keep all data. Newer columns/tables are left in
  /// place (older code ignores them); only ensure expected tables exist.
  static Future<void> downgradeSchema(
    Database db, {
    required int oldVersion,
    required int newVersion,
  }) async {
    if (!await _tableExists(db, 'notes')) {
      await createSchema(db);
      return;
    }
    await _ensureReminderTable(db);
  }

  static Future<bool> _tableExists(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
      [table],
    );
    return rows.isNotEmpty;
  }

  static Future<Set<String>> _columnNames(DatabaseExecutor db, String table) async {
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    return rows.map((r) => r['name']?.toString() ?? '').toSet();
  }

  static Future<void> _ensureReminderTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS reminder_notifications(
        id TEXT PRIMARY KEY,
        note_id TEXT NOT NULL,
        note_title TEXT NOT NULL,
        note_content TEXT NOT NULL,
        reminder_time TEXT NOT NULL,
        triggered_at TEXT NOT NULL,
        is_read INTEGER DEFAULT 0,
        is_clicked INTEGER DEFAULT 0,
        FOREIGN KEY (note_id) REFERENCES notes (id) ON DELETE CASCADE
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_reminder_triggered_at '
      'ON reminder_notifications(triggered_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_reminder_note_id '
      'ON reminder_notifications(note_id)',
    );
  }

  // 保存笔记到数据库
  Future<void> saveNote(Note note) async {
    final db = await database;
    await db.insert(
      'notes',
      note.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // 更新笔记
  Future<void> updateNote(Note note) async {
    final db = await database;
    await db.update(
      'notes',
      note.toMap(),
      where: 'id = ?',
      whereArgs: [note.id],
    );
  }

  // 删除笔记
  Future<void> deleteNote(String id) async {
    final db = await database;
    await db.delete(
      'notes',
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // 获取所有笔记
  /// 获取所有笔记（兼容旧代码）
  Future<List<Note>> getNotes() async {
    final db = await database;
    final List<Map<String, dynamic>> maps =
        await db.query('notes', orderBy: 'createdAt DESC');

    return List.generate(maps.length, (i) => Note.fromMap(maps[i]));
  }

  /// 分页获取笔记（性能优化）
  Future<List<Note>> getNotesPaged({
    int page = 0,
    int pageSize = 50,
    NotesOrderBy orderBy = NotesOrderBy.createdAtDesc,
  }) async {
    final db = await database;
    final offset = page * pageSize;

    final List<Map<String, dynamic>> maps = await db.query(
      'notes',
      orderBy: orderBy.sql,
      limit: pageSize,
      offset: offset,
    );

    return List.generate(maps.length, (i) => Note.fromMap(maps[i]));
  }

  /// 获取笔记总数
  Future<int> getNotesCount() async {
    final db = await database;
    final result = await db.rawQuery('SELECT COUNT(*) as count FROM notes');
    return result.isNotEmpty ? (result.first['count'] as int? ?? 0) : 0;
  }

  // 根据ID获取笔记
  Future<Note?> getNoteById(String id) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'notes',
      where: 'id = ?',
      whereArgs: [id],
    );

    if (maps.isEmpty) {
      return null;
    }

    return Note.fromMap(maps[0]);
  }

  // 获取未同步的笔记
  Future<List<Note>> getUnsyncedNotes() async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'notes',
      where: 'is_synced = ?',
      whereArgs: [0],
    );

    return List.generate(maps.length, (i) => Note.fromMap(maps[i]));
  }

  /// 更新笔记的服务器ID，并把提醒外键一并迁移。
  ///
  /// reminder_notifications.note_id references notes(id) without
  /// ON UPDATE CASCADE, so renaming the primary key in place violates
  /// the FK (or orphans reminders when FK enforcement is off). Instead:
  /// insert the row under the server ID, move reminders, delete the old
  /// row — all in one transaction.
  Future<void> updateNoteServerId(String localId, String serverId) async {
    if (localId == serverId) {
      await markNoteSynced(localId);
      return;
    }
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'notes',
        where: 'id = ?',
        whereArgs: [localId],
      );
      if (rows.isEmpty) {
        return;
      }
      final existing = await txn.query(
        'notes',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [serverId],
      );
      if (existing.isEmpty) {
        final moved = Map<String, dynamic>.of(rows.first)
          ..['id'] = serverId
          ..['is_synced'] = 1;
        await txn.insert('notes', moved);
      } else {
        await txn.update(
          'notes',
          {'is_synced': 1},
          where: 'id = ?',
          whereArgs: [serverId],
        );
      }
      if (await _tableExists(txn, 'reminder_notifications')) {
        await txn.update(
          'reminder_notifications',
          {'note_id': serverId},
          where: 'note_id = ?',
          whereArgs: [localId],
        );
      }
      await txn.delete('notes', where: 'id = ?', whereArgs: [localId]);
    });
  }

  // 标记笔记为已同步
  Future<void> markNoteSynced(String id) async {
    final db = await database;
    await db.update(
      'notes',
      {'is_synced': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  // 清空所有笔记
  Future<void> clearAllNotes() async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('reminder_notifications');
      await txn.delete('notes');
    });
  }

  // 批量保存笔记（upsert：存在则更新，不存在则插入）
  Future<void> saveNotes(List<Note> notes) async {
    final db = await database;
    final batch = db.batch();

    for (final note in notes) {
      batch.insert(
        'notes',
        note.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }

    await batch.commit();
  }

  /// 原子替换全部笔记。用于恢复备份，避免先清空后逐条写入导致半恢复状态。
  Future<void> replaceAllNotes(List<Note> notes) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('reminder_notifications');
      await txn.delete('notes');
      for (final note in notes) {
        await txn.insert(
          'notes',
          note.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  /// 删除服务器已不存在的本地已同步笔记（安全清理，不影响未同步数据）。
  ///
  /// Guards:
  /// - An empty [serverIds] deletes nothing unless [allowEmptyRemote] is
  ///   set explicitly: an empty-but-200 response (schema drift, proxy
  ///   shell page) must not wipe the local library.
  /// - When [accountCreator] is given (e.g. `users/1`), only rows owned
  ///   by that account are eligible, so switching server/account never
  ///   deletes the previous account's synced notes.
  /// - Archived rows are exempt; archiving is a visibility state, not a
  ///   deletion signal.
  /// - Deletion is chunked, so libraries larger than SQLite's variable
  ///   limit do not throw.
  ///
  /// Returns the number of rows deleted.
  Future<int> deleteSyncedNotesNotIn(
    List<String> serverIds, {
    String? accountCreator,
    bool allowEmptyRemote = false,
  }) async {
    if (serverIds.isEmpty && !allowEmptyRemote) {
      return 0;
    }
    final db = await database;
    final serverIdSet = serverIds.toSet();
    final rows = await db.query(
      'notes',
      columns: ['id', 'creator', 'rowStatus'],
      where: 'is_synced = 1',
    );

    final toDelete = <String>[];
    for (final row in rows) {
      final id = row['id']?.toString() ?? '';
      if (id.isEmpty || serverIdSet.contains(id)) {
        continue;
      }
      final rowStatus = row['rowStatus']?.toString() ?? 'NORMAL';
      if (rowStatus.toUpperCase().contains('ARCHIVED')) {
        continue;
      }
      if (accountCreator != null &&
          !_sameCreator(row['creator']?.toString() ?? '', accountCreator)) {
        continue;
      }
      toDelete.add(id);
    }

    var deleted = 0;
    const chunkSize = 400;
    for (var i = 0; i < toDelete.length; i += chunkSize) {
      final chunk = toDelete.sublist(
        i,
        i + chunkSize > toDelete.length ? toDelete.length : i + chunkSize,
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      deleted += await db.delete(
        'notes',
        where: 'id IN ($placeholders)',
        whereArgs: chunk,
      );
    }
    return deleted;
  }

  static bool _sameCreator(String a, String b) =>
      _normalizeCreator(a) == _normalizeCreator(b);

  static String _normalizeCreator(String creator) =>
      creator.startsWith('users/') ? creator.substring(6) : creator;

  static String _escapeLike(String value) => value
      .replaceAll(r'\', r'\\')
      .replaceAll('%', r'\%')
      .replaceAll('_', r'\_');

  // 按标签获取笔记
  Future<List<Note>> getNotesByTag(String tag) async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(
      'notes',
      where: r"tags LIKE ? ESCAPE '\'",
      whereArgs: ['%${_escapeLike(tag)}%'],
    );

    return maps.map(Note.fromMap).toList();
  }

  // 搜索笔记
  Future<List<Note>> searchNotes(String query) async {
    final normalizedQuery = query.trim();
    if (normalizedQuery.isEmpty) {
      return const [];
    }

    final db = await database;
    final pattern = '%${_escapeLike(normalizedQuery)}%';
    final List<Map<String, dynamic>> maps = await db.query(
      'notes',
      where: r"content LIKE ? ESCAPE '\' OR tags LIKE ? ESCAPE '\'",
      whereArgs: [pattern, pattern],
      orderBy: 'createdAt DESC',
    );

    return maps.map(Note.fromMap).toList();
  }

  // 获取数据库大小（估算值，单位：字节）
  Future<int> getDatabaseSize() async {
    final db = await database;
    final result = await db.rawQuery('SELECT SUM(LENGTH(content)) FROM notes');
    return (Sqflite.firstIntValue(result) ?? 0) + 1024; // 添加一些额外的元数据大小
  }

  // 将笔记导出为JSON
  Future<String> exportNotesToJson() async {
    final notes = await getNotes();
    final jsonList = notes.map((note) => note.toJson()).toList();
    return jsonEncode({
      'version': '1.0',
      'exportTime': DateTime.now().toIso8601String(),
      'notes': jsonList,
    });
  }

  /// 将单条笔记导出为带元数据的 Markdown。
  ///
  /// 正文仍是用户可读的 Markdown；顶部 front matter 让本应用重新导入时能恢复
  /// 创建时间、更新时间、标签、提醒、批注等本地字段。
  String exportNoteToMarkdown(Note note) {
    final metadata = <String, dynamic>{
      'inkrootNote': true,
      'id': note.id,
      'createdAt': note.createdAt.toIso8601String(),
      'updatedAt': note.updatedAt.toIso8601String(),
      'displayTime': note.displayTime.toIso8601String(),
      'tags': note.tags,
      'creator': note.creator,
      'isSynced': note.isSynced,
      'isPinned': note.isPinned,
      'visibility': note.visibility,
      'rowStatus': note.rowStatus,
      'resourceList': note.resourceList,
      'relations': note.relations,
      'annotations':
          note.annotations.map((annotation) => annotation.toJson()).toList(),
      'reminderTime': note.reminderTime?.toIso8601String(),
      'lastSyncTime': note.lastSyncTime?.toIso8601String(),
    };

    final buffer = StringBuffer('---\n');
    metadata.forEach((key, value) {
      buffer.writeln('$key: ${jsonEncode(value)}');
    });
    buffer.writeln('---');
    buffer.write(note.content);
    return buffer.toString();
  }

  // 导入JSON格式的笔记（兼容旧签名，只返回成功数）
  Future<int> importNotesFromJson(
    String jsonData, {
    bool overwriteExisting = false,
    bool asNewNotes = true,
  }) async =>
      (await importNotesFromJsonWithReport(
        jsonData,
        overwriteExisting: overwriteExisting,
        asNewNotes: asNewNotes,
      ))
          .imported;

  /// 导入JSON并返回三数汇总（成功/失败/跳过），部分失败不再静默。
  Future<ImportResult> importNotesFromJsonWithReport(
    String jsonData, {
    bool overwriteExisting = false,
    bool asNewNotes = true,
  }) async {
    final Map<String, dynamic> data;
    try {
      data = jsonDecode(jsonData) as Map<String, dynamic>;
    } on Object catch (e) {
      throw Exception('导入JSON笔记失败: $e');
    }
    if (data['notes'] is! List) {
      throw Exception('Invalid backup file format');
    }

    final jsonNotes = data['notes'] as List<dynamic>;
    final notes = <Note>[];
    var parseFailed = 0;
    for (final item in jsonNotes) {
      if (item is Map<String, dynamic>) {
        try {
          final note = Note.fromJson(item);
          if (note.id.isEmpty) {
            // Corrupt entry: Note.fromJson tolerates missing ids for API
            // shapes, but a backup entry without an id is not importable.
            parseFailed++;
            continue;
          }
          notes.add(note);
        } on Object catch (e) {
          parseFailed++;
          debugPrint('解析笔记失败: $e');
        }
      } else {
        parseFailed++;
      }
    }

    final result = await _importNotes(
      notes,
      overwriteExisting: overwriteExisting,
      asNewNotes: asNewNotes,
    );
    return ImportResult(
      imported: result.imported,
      failed: result.failed + parseFailed,
      skipped: result.skipped,
    );
  }

  // 导入Markdown格式的笔记（兼容旧签名）
  Future<int> importNotesFromMarkdown(
    List<String> markdownFiles,
    List<String> contents, {
    bool overwriteExisting = false,
    bool asNewNotes = true,
  }) async =>
      (await importNotesFromMarkdownWithReport(
        markdownFiles,
        contents,
        overwriteExisting: overwriteExisting,
        asNewNotes: asNewNotes,
      ))
          .imported;

  Future<ImportResult> importNotesFromMarkdownWithReport(
    List<String> markdownFiles,
    List<String> contents, {
    bool overwriteExisting = false,
    bool asNewNotes = true,
  }) async {
    if (markdownFiles.length != contents.length) {
      throw Exception('File name and content count mismatch'); // 文件名和内容数量不匹配
    }

    final notes = <Note>[];
    for (var i = 0; i < markdownFiles.length; i++) {
      final content = contents[i];
      final backupNote = _tryParseMarkdownBackupNote(content, index: i);
      if (backupNote != null) {
        notes.add(backupNote);
        continue;
      }

      final importedAt = DateTime.now().add(Duration(milliseconds: i));
      final tags = Note.extractTagsFromContent(content);

      notes.add(
        Note(
          id: 'local_${const Uuid().v4()}',
          content: content,
          createdAt: importedAt,
          updatedAt: importedAt,
          tags: tags,
        ),
      );
    }

    return _importNotes(
      notes,
      overwriteExisting: overwriteExisting,
      asNewNotes: asNewNotes,
    );
  }

  // 导入纯文本格式的笔记（兼容旧签名）
  Future<int> importNotesFromText(
    List<String> textFiles,
    List<String> contents, {
    bool overwriteExisting = false,
    bool asNewNotes = true,
  }) async =>
      (await importNotesFromTextWithReport(
        textFiles,
        contents,
        overwriteExisting: overwriteExisting,
        asNewNotes: asNewNotes,
      ))
          .imported;

  Future<ImportResult> importNotesFromTextWithReport(
    List<String> textFiles,
    List<String> contents, {
    bool overwriteExisting = false,
    bool asNewNotes = true,
  }) async {
    if (textFiles.length != contents.length) {
      throw Exception('File name and content count mismatch'); // 文件名和内容数量不匹配
    }

    final notes = <Note>[];

    for (var i = 0; i < textFiles.length; i++) {
      final content = contents[i];
      final backupNotes = _tryParseTextBackupNotes(content);
      if (backupNotes.isNotEmpty) {
        notes.addAll(backupNotes);
        continue;
      }

      final importedAt = DateTime.now().add(Duration(milliseconds: i));
      final tags = Note.extractTagsFromContent(content);

      notes.add(
        Note(
          id: 'local_${const Uuid().v4()}',
          content: content,
          createdAt: importedAt,
          updatedAt: importedAt,
          tags: tags,
        ),
      );
    }

    return _importNotes(
      notes,
      overwriteExisting: overwriteExisting,
      asNewNotes: asNewNotes,
    );
  }

  Note? _tryParseMarkdownBackupNote(String content, {required int index}) {
    final match = RegExp(
      r'^---\r?\n(.*?)\r?\n---\r?\n?',
      dotAll: true,
    ).firstMatch(content);
    if (match == null) {
      return null;
    }

    final metadata = <String, dynamic>{};
    for (final line in const LineSplitter().convert(match.group(1) ?? '')) {
      final separator = line.indexOf(':');
      if (separator <= 0) {
        continue;
      }
      final key = line.substring(0, separator).trim();
      final rawValue = line.substring(separator + 1).trim();
      if (key.isEmpty) {
        continue;
      }
      try {
        metadata[key] = jsonDecode(rawValue);
      } on Object {
        metadata[key] = rawValue;
      }
    }

    if (metadata['inkrootNote'] != true) {
      return null;
    }

    final body = content.substring(match.end);
    final json = <String, dynamic>{
      ...metadata,
      'id': metadata['id']?.toString().isNotEmpty ?? false
          ? metadata['id']
          : 'local_${const Uuid().v4()}',
      'content': body,
    };

    return Note.fromJson(json);
  }

  List<Note> _tryParseTextBackupNotes(String content) {
    final notes = <Note>[];
    final blockRegex = RegExp(
      r'--- 笔记 (.*?) ---\r?\n'
      r'创建时间: (.*?)\r?\n'
      r'更新时间: (.*?)\r?\n'
      r'标签: (.*?)\r?\n'
      r'内容:\r?\n'
      r'(.*?)(?:\r?\n-{20,}\r?\n|$)',
      dotAll: true,
    );

    for (final match in blockRegex.allMatches(content)) {
      final id = match.group(1)?.trim();
      final createdAt = _parseBackupDate(match.group(2));
      final updatedAt = _parseBackupDate(match.group(3));
      final rawTags = match.group(4)?.trim() ?? '';
      final body = match.group(5) ?? '';
      if (createdAt == null || updatedAt == null || id == null || id.isEmpty) {
        continue;
      }

      final tags = rawTags.isEmpty
          ? Note.extractTagsFromContent(body)
          : rawTags
              .split(',')
              .map((tag) => tag.trim())
              .where((tag) => tag.isNotEmpty)
              .toList();
      notes.add(
        Note(
          id: id,
          content: body.trimRight(),
          createdAt: createdAt,
          updatedAt: updatedAt,
          tags: tags,
        ),
      );
    }

    return notes;
  }

  DateTime? _parseBackupDate(String? rawDate) {
    if (rawDate == null) {
      return null;
    }
    final value = rawDate.trim();
    return DateTime.tryParse(value) ??
        DateTime.tryParse(value.replaceFirst(' ', 'T'));
  }

  // 内部方法：导入笔记通用逻辑，返回三数汇总
  Future<ImportResult> _importNotes(
    List<Note> notes, {
    bool overwriteExisting = false,
    bool asNewNotes = true,
  }) async {
    final db = await database;
    var imported = 0;
    var failed = 0;
    var skipped = 0;

    await db.transaction((txn) async {
      for (final note in notes) {
        try {
          if (asNewNotes) {
            // 作为新笔记导入，使用新ID
            final newNote = note.copyWith(
              id: 'local_${const Uuid().v4()}',
              isSynced: false,
              relations: const [],
              clearLastSyncTime: true,
            );

            await txn.insert(
              'notes',
              newNote.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            imported++;
          } else if (overwriteExisting) {
            // 检查是否存在相同ID的笔记
            final exists = Sqflite.firstIntValue(
                  await txn.rawQuery(
                    'SELECT COUNT(*) FROM notes WHERE id = ?',
                    [note.id],
                  ),
                ) ??
                0;

            if (exists > 0) {
              // 存在则更新
              await txn.update(
                'notes',
                note.toMap(),
                where: 'id = ?',
                whereArgs: [note.id],
              );
            } else {
              // 不存在则插入
              await txn.insert(
                'notes',
                note.toMap(),
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            }
            imported++;
          } else {
            // 检查是否存在相同ID的笔记
            final exists = Sqflite.firstIntValue(
                  await txn.rawQuery(
                    'SELECT COUNT(*) FROM notes WHERE id = ?',
                    [note.id],
                  ),
                ) ??
                0;

            // 只有不存在时才插入
            if (exists == 0) {
              await txn.insert(
                'notes',
                note.toMap(),
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
              imported++;
            } else {
              skipped++;
            }
          }
        } on Object catch (e) {
          failed++;
          debugPrint('导入单条笔记失败: $e');
        }
      }
    });

    return ImportResult(
      imported: imported,
      failed: failed,
      skipped: skipped,
    );
  }

  // 批量更新笔记（增量同步专用）
  Future<void> updateNotesBatch(List<Note> notes) async {
    if (notes.isEmpty) {
      return;
    }

    final db = await database;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final note in notes) {
        batch.update(
          'notes',
          note.toMap(),
          where: 'id = ?',
          whereArgs: [note.id],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  // 批量插入笔记（增量同步专用）
  Future<void> insertNotesBatch(List<Note> notes) async {
    if (notes.isEmpty) {
      return;
    }

    final db = await database;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final note in notes) {
        batch.insert(
          'notes',
          note.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }
}
