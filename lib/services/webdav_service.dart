import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:inkroot/models/webdav_config.dart';
import 'package:inkroot/services/http/api_client.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

/// WebDAV 请求失败（带 HTTP 状态码）。
///
/// 调用方必须据此区分 404（远程不存在，可视为首次同步）与
/// 401/403/5xx/网络错误（必须中止，绝不能当首次同步覆盖远程）。
class WebDavException implements Exception {
  const WebDavException({required this.message, this.statusCode});

  final String message;
  final int? statusCode;

  bool get isNotFound => statusCode == 404;

  @override
  String toString() =>
      'WebDavException(statusCode: $statusCode, message: $message)';
}

/// 从底层错误中提取 HTTP 状态码（webdav_client 抛 DioError，
/// 其 response.statusCode 为真实状态；不引入 dio 直接依赖，用动态读取）。
int? webDavStatusCodeOf(Object error) {
  if (error is WebDavException) {
    return error.statusCode;
  }
  try {
    final dynamic dynamicError = error;
    // ignore: avoid_dynamic_calls
    final dynamic response = dynamicError.response;
    // ignore: avoid_dynamic_calls
    final dynamic statusCode = response?.statusCode;
    if (statusCode is int) {
      return statusCode;
    }
  } on Object {
    // 不是带 response 的错误类型。
  }
  return null;
}

bool isWebDavNotFound(Object error) => webDavStatusCodeOf(error) == 404;

WebDavException wrapWebDavError(Object error, String action) {
  if (error is WebDavException) {
    return error;
  }
  return WebDavException(
    message: '$action失败: $error',
    statusCode: webDavStatusCodeOf(error),
  );
}

/// WebDAV 客户端服务
///
/// 提供与 WebDAV 服务器通信的基础功能
class WebDavService {
  webdav.Client? _client;
  WebDavConfig? _config;

  /// 初始化客户端
  Future<void> initialize(WebDavConfig config) async {
    if (!config.isValid) {
      throw Exception('WebDAV 配置无效');
    }
    // 传输安全在服务层强制执行：恢复/导入的配置也不能绕过设置页校验，
    // 避免密码经公网 http 明文发送。
    if (!config.usesSecureTransport) {
      throw Exception('WebDAV 服务器必须使用 HTTPS（本机/内网 HTTP 除外）');
    }

    _config = config;
    _client = webdav.newClient(
      config.serverUrl,
      user: config.username,
      password: config.password,
    );

    // 超时与统一底座 standard 档对齐。WebDAV 协议走 webdav_client
    // （Dio），不经 ApiClient 管线；错误已由 WebDavException 类型化。
    final timeoutMs = ApiTimeouts.standard.inMilliseconds;
    _client!.setConnectTimeout(timeoutMs);
    _client!.setSendTimeout(timeoutMs);
    _client!.setReceiveTimeout(timeoutMs);
  }

  /// 测试连接
  Future<bool> testConnection() async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }
      final config = _config;
      if (config == null) {
        throw Exception('WebDAV 配置缺失');
      }

      // 尝试列出根目录
      await _client!.readDir('/');
      final probePath =
          '${config.fullSyncPath}.inkroot-connection-${DateTime.now().millisecondsSinceEpoch}.txt';
      await uploadFile(probePath, 'InkRoot WebDAV connection test');
      try {
        await deleteFile(probePath);
      } on Object {
        // 删除探测文件是清理动作；连接测试只要求目录可写。
      }

      return true;
    } on Object {
      return false;
    }
  }

  /// 创建文件夹
  Future<void> createFolder(String path) async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }

      await _ensureDirectoryExists(path);
    } on Object catch (e) {
      // 如果文件夹已存在，不抛出异常
      if (!e.toString().contains('405') &&
          !e.toString().contains('already exists')) {
        rethrow;
      }
    }
  }

  /// 检查文件/文件夹是否存在。
  ///
  /// 只有确凿的 404 / 父目录列表中无此文件才返回 false；
  /// 鉴权失败、网络错误等一律抛出，绝不伪装成"不存在"
  /// （否则上层会把远程当空并覆盖）。
  Future<bool> exists(String path) async {
    if (_client == null) {
      throw Exception('客户端未初始化');
    }
    try {
      if (path.endsWith('/')) {
        await _client!.readDir(path);
        return true;
      }
      final parentPath = path.substring(0, path.lastIndexOf('/') + 1);
      final fileName = path.substring(path.lastIndexOf('/') + 1);
      final files = await _client!.readDir(parentPath);
      return files.any((file) => file.name == fileName);
    } on Object catch (e) {
      if (isWebDavNotFound(e)) {
        return false;
      }
      throw wrapWebDavError(e, '检查远程路径是否存在');
    }
  }

  /// 递归创建文件夹路径
  Future<void> _ensureDirectoryExists(String path) async {
    if (path.isEmpty || path == '/') {
      return;
    }

    // 移除末尾的斜杠
    final cleanPath =
        path.endsWith('/') ? path.substring(0, path.length - 1) : path;

    // 检查路径是否已存在
    if (await exists('$cleanPath/')) {
      return;
    }

    // 分割路径
    final parts = cleanPath.split('/').where((p) => p.isNotEmpty).toList();
    var currentPath = '/';

    // 递归创建每一级目录
    for (final part in parts) {
      currentPath += '$part/';
      try {
        // 检查目录是否存在
        if (!await exists(currentPath)) {
          await _client!.mkdir(currentPath);
        }
      } on Object catch (e) {
        // 如果是405错误（目录已存在），忽略
        if (e.toString().contains('405') ||
            e.toString().contains('already exists')) {
        } else {
          rethrow;
        }
      }
    }
  }

  /// 上传文件（文本）
  Future<void> uploadFile(String remotePath, String content) async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }

      final bytes = utf8.encode(content);

      // 自动创建所有必需的父目录
      final parentDir = remotePath.substring(0, remotePath.lastIndexOf('/'));
      if (parentDir.isNotEmpty && parentDir != '/') {
        await _ensureDirectoryExists('$parentDir/');
      }

      await _client!.write(remotePath, bytes);
    } on Object {
      rethrow;
    }
  }

  /// 上传二进制文件（图片等）
  Future<void> uploadBinaryFile(String remotePath, List<int> bytes) async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }

      // 自动创建所有必需的父目录
      final parentDir = remotePath.substring(0, remotePath.lastIndexOf('/'));
      if (parentDir.isNotEmpty && parentDir != '/') {
        await _ensureDirectoryExists('$parentDir/');
      }

      // 转换为 Uint8List
      final uint8List = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
      await _client!.write(remotePath, uint8List);
    } on Object {
      rethrow;
    }
  }

  /// 下载文件（文本）。失败抛 [WebDavException] 并保留 HTTP 状态码，
  /// 上层据此区分 404 与其它错误。
  Future<String> downloadFile(String remotePath) async {
    if (_client == null) {
      throw Exception('客户端未初始化');
    }
    try {
      final bytes = await _client!.read(remotePath);
      return utf8.decode(bytes);
    } on Object catch (e) {
      throw wrapWebDavError(e, '下载远程文件');
    }
  }

  /// 下载二进制文件（图片等）
  Future<List<int>> downloadBinaryFile(String remotePath) async {
    if (_client == null) {
      throw Exception('客户端未初始化');
    }
    try {
      return await _client!.read(remotePath);
    } on Object catch (e) {
      throw wrapWebDavError(e, '下载远程文件');
    }
  }

  /// 删除文件
  Future<void> deleteFile(String remotePath) async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }

      await _client!.remove(remotePath);
    } on Object {
      rethrow;
    }
  }

  /// 列出文件夹内容
  Future<List<webdav.File>> listFiles(String path) async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }

      final list = await _client!.readDir(path);

      return list;
    } on Object {
      rethrow;
    }
  }

  /// 获取文件信息。只有 404 返回 null，鉴权/网络错误抛出，
  /// 不得伪装成"文件不存在"。
  Future<webdav.File?> getFileInfo(String path) async {
    if (_client == null) {
      throw Exception('客户端未初始化');
    }
    try {
      final list = await _client!.readDir(path);
      if (list.isNotEmpty) {
        return list.first;
      }
      return null;
    } on Object catch (e) {
      if (isWebDavNotFound(e)) {
        return null;
      }
      throw wrapWebDavError(e, '获取远程文件信息');
    }
  }

  /// 移动/重命名文件
  Future<void> moveFile(String fromPath, String toPath) async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }

      await _client!.copy(fromPath, toPath, true);
      await _client!.remove(fromPath);
    } on Object {
      rethrow;
    }
  }

  /// 复制文件
  Future<void> copyFile(
    String fromPath,
    String toPath, {
    bool overwrite = false,
  }) async {
    try {
      if (_client == null) {
        throw Exception('客户端未初始化');
      }

      await _client!.copy(fromPath, toPath, overwrite);
    } on Object {
      rethrow;
    }
  }

  /// 获取当前配置
  WebDavConfig? get config => _config;

  /// 释放资源
  void dispose() {
    _client = null;
    _config = null;
  }
}
