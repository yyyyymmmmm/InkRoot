part of 'app_provider.dart';

/// Reminder and notification domain of AppProvider. cancelNoteReminder stays in the core class because it implements NotificationAppProviderBridge.
///
/// Split out of the AppProvider god class as an extension part file:
/// same library, so private state access and notifyListeners timing
/// are unchanged and every existing call site keeps working.
extension AppProviderReminders on AppProvider {
  Future<void> initializeNotificationService() async {
    if (_notificationServiceInitialized) {
      // 已初始化，跳过
      return;
    }

    try {
      // 🔥 清理过期的提醒通知（首次启动时执行）
      await _cleanupOldReminderNotifications();

      await _notificationService.initialize();

      // 设置通知点击回调 - 跳转到笔记详情页并清除提醒
      _notificationService.setNotificationTapCallback((noteIdInt) async {
        // 🔥 关键修复：使用noteIdMapping找到原始的noteId字符串
        final noteIdString = NotificationService.noteIdMapping[noteIdInt];

        if (noteIdString == null) {
          return;
        }

        // 等待一小段时间确保界面完全准备好
        await Future.delayed(const Duration(milliseconds: 300));

        // 🔥 关键修复：使用全局的appRouter，不依赖context
        // 需要从main.dart传入appRouter引用，或者使用其他方式获取
        // 暂时先尝试取消提醒

        // 🔥 自动清除已触发的提醒（市面上常见做法）
        try {
          await cancelNoteReminder(noteIdString);
        } on Object catch (_) {
          // Reminder cleanup is best-effort during notification callbacks.
        }

        // 后续如需点击通知直达详情页，需要由 main.dart 注入 appRouter。
      });

      _notificationServiceInitialized = true;
    } on Object catch (_) {
      // Notifications are optional; app startup must continue without them.
    }
  }

  Future<bool> setNoteReminder(String noteId, DateTime reminderTime) async {
    try {
      // 查找笔记
      final noteIndex = _notes.indexWhere((note) => note.id == noteId);
      if (noteIndex == -1) {
        throw Exception('笔记不存在');
      }

      final note = _notes[noteIndex];

      // 设置通知（传递原始noteId字符串）
      final success = await _notificationService.scheduleNoteReminder(
        noteId: noteId.hashCode,
        noteIdString: noteId, // 🔥 传递原始字符串ID
        title: '📝 笔记提醒',
        body: note.content.length > 50
            ? '${note.content.substring(0, 50)}...'
            : note.content,
        reminderTime: reminderTime,
      );

      if (!success) {
        return false;
      }

      // 通知调度成功后再写入提醒时间，避免失败时 UI 显示假提醒。
      final updatedNote = note.copyWith(reminderTime: reminderTime);
      _notes[noteIndex] = updatedNote;
      await _databaseService.updateNote(updatedNote);

      notifyListeners();

      if (kDebugMode) {
        debugPrint('AppProvider: 成功设置笔记提醒，时间: $reminderTime');
      }

      return success;
    } on Object {
      rethrow;
    }
  }

  /// 🔥 清理过期的提醒通知（保留最近30天的记录）
  Future<void> _cleanupOldReminderNotifications() async {
    try {
      final allReminders =
          await _reminderNotificationService.getAllReminderNotifications();
      final cutoffDate = DateTime.now().subtract(const Duration(days: 30));

      var deletedCount = 0;
      for (final reminder in allReminders) {
        // 删除30天前的已读记录
        if (reminder.isRead && reminder.triggeredAt.isBefore(cutoffDate)) {
          await _reminderNotificationService
              .deleteReminderNotification(reminder.id);
          deletedCount++;
        }
      }

      if (kDebugMode && deletedCount > 0) {}
    } on Object catch (_) {
      // Old reminder cleanup is opportunistic.
    }
  }

  /// 🔥 保存提醒通知到数据库（市场主流做法：通知触发时立即保存）
  Future<void> saveReminderNotificationToDatabase({
    required String noteIdString,
    required String title,
    required String body,
    required DateTime triggerTime,
  }) async {
    try {
      final reminderNotification = ReminderNotification(
        id: const Uuid().v4(),
        noteId: noteIdString,
        noteTitle: title,
        noteContent: body,
        reminderTime: triggerTime,
        triggeredAt: DateTime.now(),
      );

      await _reminderNotificationService
          .saveReminderNotification(reminderNotification);

      // 更新未读通知数量
      await _updateUnreadCount();
      notifyListeners();
    } on Object catch (_) {
      // Persisting triggered reminders is best-effort.
    }
  }

  DateTime? getNoteReminderTime(String noteId) {
    try {
      final note = _notes.firstWhere((note) => note.id == noteId);
      return note.reminderTime;
    } on Object {
      return null;
    }
  }

  /// 清理所有过期的提醒（应用启动时调用）
  /// 参考大厂应用：只清理已经过期超过1分钟的提醒，避免误删刚设置的提醒
  Future<void> clearExpiredReminders() async {
    try {
      final now = DateTime.now();
      // 给1分钟的宽限期，避免时区、时间同步等问题导致的误删
      final threshold = now.subtract(const Duration(minutes: 1));
      var clearedCount = 0;

      for (final note in _notes) {
        // 只清理已经过期超过1分钟的提醒
        if (note.reminderTime != null &&
            note.reminderTime!.isBefore(threshold)) {
          await cancelNoteReminder(note.id);
          clearedCount++;
        }
      }

      if (clearedCount > 0) {
        notifyListeners();
      }
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 清理过期提醒失败: $e');
      }
    }
  }
}
