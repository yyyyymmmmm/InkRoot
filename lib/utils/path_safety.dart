import 'package:path/path.dart' as p;

/// 路径与 URL 安全工具（WebDAV / 本地备份 / flomo 导入共用一份实现）。
///
/// 原则：外部数据（远程备份、导入文件、笔记内容）里出现的路径一律不可信，
/// 规范化后必须仍落在应用目录内才允许读取；越界返回 null，调用方拒绝并计数。

/// 把 [candidate] 规范化并限定在 [baseDir] 内。
///
/// - 相对路径按 [baseDir] 解析；
/// - `file://` 与绝对路径仅当规范化后仍在 [baseDir] 内才放行；
/// - `../` 穿越、同前缀兄弟目录、http(s) URL、空路径一律返回 null。
String? resolveWithinDirectory(String baseDir, String candidate) {
  final trimmed = candidate.trim();
  if (trimmed.isEmpty || baseDir.trim().isEmpty) {
    return null;
  }

  var pathPart = trimmed;
  if (pathPart.startsWith('file://')) {
    final uri = Uri.tryParse(pathPart);
    if (uri == null) {
      return null;
    }
    // file://host/path 中 host 非空且非 localhost 视为外部路径，拒绝。
    if (uri.host.isNotEmpty && uri.host != 'localhost') {
      return null;
    }
    pathPart = Uri.decodeComponent(uri.path);
  } else if (RegExp('^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(pathPart)) {
    // http/https 等远程 URL 不是本地路径。
    return null;
  }

  final normalizedBase = p.normalize(p.absolute(baseDir));
  final resolved = p.normalize(
    p.isAbsolute(pathPart)
        ? pathPart
        : p.join(normalizedBase, pathPart),
  );

  if (resolved == normalizedBase) {
    return null;
  }
  if (!p.isWithin(normalizedBase, resolved)) {
    return null;
  }
  return resolved;
}

/// 是否为本机或私网主机（http 明文仅允许这类目标）。
bool isPrivateOrLocalHost(String host) {
  final normalized = host.trim().toLowerCase();
  if (normalized.isEmpty) {
    return false;
  }
  if (normalized == 'localhost' ||
      normalized == '127.0.0.1' ||
      normalized == '::1' ||
      normalized.endsWith('.local')) {
    return true;
  }
  if (normalized.startsWith('192.168.') || normalized.startsWith('10.')) {
    return true;
  }
  return RegExp(r'^172\.(1[6-9]|2\d|3[0-1])\.').hasMatch(normalized);
}

/// URL 是否走安全传输：https 任意主机，或 http 仅本机/私网。
///
/// 与 WebDavConfig.usesSecureTransport 同一规则，供 AI 自定义 URL、
/// WebDAV 配置等共用，避免各写一份。
bool usesSecureTransportForUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.host.isEmpty) {
    return false;
  }
  if (uri.scheme == 'https') {
    return true;
  }
  if (uri.scheme != 'http') {
    return false;
  }
  return isPrivateOrLocalHost(uri.host);
}

/// 外部链接 scheme 白名单：仅 http/https/mailto 可交给系统打开。
bool isSafeLaunchUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) {
    return false;
  }
  switch (uri.scheme.toLowerCase()) {
    case 'http':
    case 'https':
      return uri.host.isNotEmpty;
    case 'mailto':
      return uri.path.isNotEmpty;
    default:
      return false;
  }
}

/// 更新下载 URL 白名单：https 且主机为自有域名或本仓 GitHub 发布页。
/// 更新响应未签名，下载地址全由服务器下发，必须在此收口，
/// 防止服务器被攻陷/中间人把用户导向任意 APK。
bool isTrustedUpdateUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
    return false;
  }
  final host = uri.host.toLowerCase();
  if (host == 'didichou.site' || host.endsWith('.didichou.site')) {
    return true;
  }
  if (host == 'github.com' &&
      uri.path.startsWith('/yyyyymmmmm/InkRoot/')) {
    return true;
  }
  return false;
}
