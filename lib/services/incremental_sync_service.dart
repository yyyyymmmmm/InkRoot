import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:inkroot/config/app_config.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/services/database_service.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';
import 'package:inkroot/services/sync_merge_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Uploads one local note to the server. Supplied by AppProvider, which
/// owns ID remapping, relations and image handling.
typedef NoteUploader = Future<void> Function(Note note);

/// Incremental sync: upload local changes, download server changes and
/// reconcile deletions in one pass.
///
/// Honesty rules (Issue #19 family):
/// - A note that fails to upload is counted in [SyncResult.failedCount];
///   the result is never reported as a full success.
/// - The last-sync watermark is the newest server `updatedAt` seen, never
///   the device clock, so clock skew cannot skip notes.
/// - Archived server notes are never resurrected locally; a local synced
///   copy of a note archived on the server is removed.
/// - An empty (but "complete") remote list never bulk-deletes local
///   synced notes; that shape is treated as a suspicious response.
/// - The watermark is scoped to server + account, and [matchesScope]
///   lets the owner drop this instance when server/token changes.
class IncrementalSyncService {
  IncrementalSyncService(
    this._databaseService,
    this._apiService, {
    NoteUploader? uploadNote,
    String? accountCreator,
  })  : _uploadNote = uploadNote,
        _accountCreator = accountCreator,
        _baseUrl = _apiService?.baseUrl,
        _token = _apiService?.token;

  final DatabaseService _databaseService;
  final MemosApiServiceFixed? _apiService;
  final NoteUploader? _uploadNote;
  final String? _accountCreator;
  final String? _baseUrl;
  final String? _token;

  static const String _lastSyncTimeKey = AppConfig.prefKeyLastSyncTime;

  /// Whether this instance still belongs to [baseUrl]/[token]. The owner
  /// must recreate the service when this returns false (server switch,
  /// re-login, token rotation), otherwise sync would keep using the old
  /// endpoint and credentials.
  bool matchesScope({required String? baseUrl, required String? token}) =>
      _baseUrl == baseUrl && _token == token;

  String get _scopedLastSyncKey {
    final scope = '${_baseUrl ?? ''}|${_accountCreator ?? ''}';
    return '$_lastSyncTimeKey:${base64Url.encode(utf8.encode(scope))}';
  }

  Future<SyncResult> incrementalSync() async {
    final api = _apiService;
    if (api == null) {
      throw Exception('API服务未初始化');
    }

    final startTime = DateTime.now();
    var uploaded = 0;
    var failed = 0;
    Object? firstError;

    // 1. Upload local unsynced notes first, so the download merge below
    //    never overwrites a local edit that has not reached the server.
    final unsynced = await _databaseService.getUnsyncedNotes();
    final failedUploadIds = <String>{};
    for (final note in unsynced) {
      if (!note.isNormal) {
        continue;
      }
      final uploader = _uploadNote;
      if (uploader == null) {
        failed++;
        failedUploadIds.add(note.id);
        firstError ??= Exception('增量同步未配置上传通道');
        continue;
      }
      try {
        await uploader(note);
        uploaded++;
      } on Object catch (e) {
        failed++;
        failedUploadIds.add(note.id);
        firstError ??= e;
        debugPrint('IncrementalSync: 上传失败 ${note.id}: $e');
      }
    }

    // 2. Download the server list (the API has no updatedAfter filter we
    //    can rely on across versions, so filter locally by watermark).
    final lastSyncTime = await _getLastSyncTime();
    final response = await api.getMemos();
    final isRemoteComplete = response['isComplete'] as bool? ?? true;
    final memosList = response['memos'] as List<dynamic>? ?? const [];
    final serverNotes = memosList
        .map((memo) => Note.fromJson(memo as Map<String, dynamic>))
        .toList();
    final visibleNotes = serverNotes.where((n) => n.isNormal).toList();
    final archivedIds =
        serverNotes.where((n) => n.isArchived).map((n) => n.id).toSet();

    final localNotes = await _databaseService.getNotes();
    final localIds = localNotes.map((n) => n.id).toSet();
    final localSyncedForAccount = localNotes
        .where(
          (n) =>
              n.isSynced &&
              n.isNormal &&
              (_accountCreator == null ||
                  _sameCreator(n.creator, _accountCreator!)),
        )
        .length;

    // 3. Merge changed/new visible notes. Notes whose upload just failed
    //    keep their local version.
    final toMerge = visibleNotes.where((note) {
      if (failedUploadIds.contains(note.id)) {
        return false;
      }
      if (!localIds.contains(note.id)) {
        return true;
      }
      return lastSyncTime == null || note.updatedAt.isAfter(lastSyncTime);
    }).toList();
    final plan = planSyncMerge(localNotes: localNotes, updatedNotes: toMerge);
    if (plan.toUpdate.isNotEmpty) {
      await _databaseService.updateNotesBatch(plan.toUpdate);
    }
    if (plan.toInsert.isNotEmpty) {
      await _databaseService.insertNotesBatch(plan.toInsert);
    }

    // 4. Reconcile deletions, guarded against suspicious empty remotes.
    var deleted = 0;
    if (isRemoteComplete) {
      if (visibleNotes.isEmpty && localSyncedForAccount > 0) {
        failed++;
        firstError ??= Exception(
          '服务器返回空列表，但本地有 $localSyncedForAccount 条已同步笔记，已保留本地数据未删除',
        );
      } else {
        deleted += await _databaseService.deleteSyncedNotesNotIn(
          visibleNotes.map((n) => n.id).toList(),
          accountCreator: _accountCreator,
          allowEmptyRemote: visibleNotes.isEmpty,
        );
      }
    }
    // Notes archived on the server: drop the local synced copy instead
    // of resurrecting it on the next refresh.
    for (final id in archivedIds) {
      final local = localNotes.where((n) => n.id == id).firstOrNull;
      if (local != null && local.isSynced && local.isNormal) {
        await _databaseService.deleteNote(id);
        deleted++;
      }
    }

    // 5. Advance the watermark to the newest server timestamp seen.
    //    Never the device clock: a fast device clock would skip notes
    //    edited on other devices, a slow one would re-download forever.
    DateTime? newestServerUpdate;
    for (final note in serverNotes) {
      if (newestServerUpdate == null ||
          note.updatedAt.isAfter(newestServerUpdate)) {
        newestServerUpdate = note.updatedAt;
      }
    }
    if (newestServerUpdate != null &&
        (lastSyncTime == null || newestServerUpdate.isAfter(lastSyncTime))) {
      await _updateLastSyncTime(newestServerUpdate);
    }

    final totalCount = await _databaseService.getNotesCount();
    return SyncResult(
      success: failed == 0,
      totalNotes: totalCount,
      updatedNotes: plan.updatedCount,
      newNotes: plan.newCount,
      deletedNotes: deleted,
      uploadedNotes: uploaded,
      failedCount: failed,
      duration: DateTime.now().difference(startTime),
      error: firstError,
    );
  }

  static bool _sameCreator(String a, String b) =>
      _normalizeCreator(a) == _normalizeCreator(b);

  static String _normalizeCreator(String creator) =>
      creator.startsWith('users/') ? creator.substring(6) : creator;

  Future<DateTime?> _getLastSyncTime() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final timestamp = prefs.getInt(_scopedLastSyncKey);
      if (timestamp == null) {
        return null;
      }
      return DateTime.fromMillisecondsSinceEpoch(timestamp);
    } on Object {
      return null;
    }
  }

  Future<void> _updateLastSyncTime(DateTime time) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        _scopedLastSyncKey,
        time.millisecondsSinceEpoch,
      );
    } on Object catch (_) {
      // Watermark is an optimization; failure must not break sync.
    }
  }

  /// Resets the watermark for this server/account scope (next sync is a
  /// full merge). Other scopes keep their own watermark.
  Future<void> resetSyncState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_scopedLastSyncKey);
    } on Object catch (_) {
      // Resetting sync state is best-effort.
    }
  }
}

/// Typed sync outcome shared by every sync entry point. Callers must
/// branch on [isSuccess]/[failedCount], never assume success.
class SyncResult {
  const SyncResult({
    required this.success,
    this.totalNotes = 0,
    this.updatedNotes = 0,
    this.newNotes = 0,
    this.deletedNotes = 0,
    this.uploadedNotes = 0,
    this.failedCount = 0,
    this.duration = Duration.zero,
    this.error,
  });

  const SyncResult.failure(this.error)
      : success = false,
        totalNotes = 0,
        updatedNotes = 0,
        newNotes = 0,
        deletedNotes = 0,
        uploadedNotes = 0,
        failedCount = 1,
        duration = Duration.zero;

  final bool success;
  final int totalNotes;
  final int updatedNotes;
  final int newNotes;
  final int deletedNotes;
  final int uploadedNotes;
  final int failedCount;
  final Duration duration;
  final Object? error;

  /// Alias matching the upload-count wording used by callers/tests.
  int get uploadedCount => uploadedNotes;

  /// Full success only: nothing failed and no error was recorded.
  bool get isSuccess => success && failedCount == 0 && error == null;

  /// Some work landed but something also failed.
  bool get isPartialSuccess =>
      !isSuccess && (uploadedNotes > 0 || updatedNotes > 0 || newNotes > 0);

  String get userMessage {
    if (isSuccess) {
      return '同步成功';
    }
    final reason = error?.toString().replaceFirst('Exception: ', '');
    if (failedCount > 0 && reason != null && reason.isNotEmpty) {
      return '同步未完全成功（$failedCount 条失败）：$reason';
    }
    return '同步失败${reason == null ? '' : '：$reason'}';
  }

  @override
  String toString() =>
      'SyncResult(success: $success, 上传: $uploadedNotes, 新增: $newNotes, '
      '更新: $updatedNotes, 删除: $deletedNotes, 失败: $failedCount, '
      '总计: $totalNotes, 耗时: ${duration.inMilliseconds}ms)';
}

/// Merge outcome counts (kept for existing callers/tests).
class MergeResult {
  MergeResult({
    required this.newCount,
    required this.updatedCount,
    required this.deletedCount,
    required this.totalCount,
  });
  final int newCount;
  final int updatedCount;
  final int deletedCount;
  final int totalCount;
}
