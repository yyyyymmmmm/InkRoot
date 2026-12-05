/// 远程配置（静态 JSON，仓内 config/remote-config.json）。
///
/// 取代旧自有后端的更新检查与公告：
/// 改仓内 JSON 推 main 即生效，客户端经 CDN 双源拉取，失败静默。
/// 字段全部可选/可空，解析容错：形状不对的字段按缺省处理，
/// 绝不因配置写错阻断 App 使用。
class RemoteConfig {
  const RemoteConfig({
    this.latestVersion = '',
    this.downloadUrl = '',
    this.releaseNotes = const [],
    this.announcement,
    this.minSupportedVersion = '',
  });

  factory RemoteConfig.fromJson(Map<String, dynamic> json) {
    final notes = json['releaseNotes'];
    final announcement = json['announcement'];
    return RemoteConfig(
      latestVersion: _asString(json['latestVersion']),
      downloadUrl: _asString(json['downloadUrl']),
      releaseNotes: notes is List
          ? notes
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList()
          : const [],
      announcement: announcement is Map<String, dynamic>
          ? RemoteAnnouncement.fromJson(announcement)
          : null,
      minSupportedVersion: _asString(json['minSupportedVersion']),
    );
  }

  static String _asString(Object? value) => value is String ? value.trim() : '';

  /// 最新版本号（如 1.2.0），空表示不提示更新。
  final String latestVersion;

  /// 下载地址（GitHub 发布页），展示前仍须过 isTrustedUpdateUrl 白名单。
  final String downloadUrl;

  /// 更新说明逐条。
  final List<String> releaseNotes;

  /// 公告，null 或正文为空表示无公告。
  final RemoteAnnouncement? announcement;

  /// 最低支持版本：当前版本低于它时强制更新。空表示不强制。
  final String minSupportedVersion;

  bool hasUpdate(String currentVersion) =>
      latestVersion.isNotEmpty &&
      compareVersions(currentVersion, latestVersion) < 0;

  bool isForceUpdate(String currentVersion) =>
      minSupportedVersion.isNotEmpty &&
      compareVersions(currentVersion, minSupportedVersion) < 0;
}

class RemoteAnnouncement {
  const RemoteAnnouncement({this.title = '', this.body = '', this.url});

  factory RemoteAnnouncement.fromJson(Map<String, dynamic> json) {
    final url = json['url'];
    return RemoteAnnouncement(
      title: RemoteConfig._asString(json['title']),
      body: RemoteConfig._asString(json['body']),
      url: url is String && url.trim().isNotEmpty ? url.trim() : null,
    );
  }

  final String title;
  final String body;
  final String? url;

  bool get isEmpty => body.isEmpty;

  /// 已读状态的稳定标识：内容变了才算新公告。
  String get readId => 'remote_announcement:$title\n$body';
}

/// 语义化版本比较：返回负数/0/正数表示 a 小于/等于/大于 b。
/// 容忍 v 前缀、+build 后缀与缺段（1.2 == 1.2.0）；无法解析的段按 0。
int compareVersions(String a, String b) {
  final pa = _versionParts(a);
  final pb = _versionParts(b);
  final length = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < length; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) {
      return va.compareTo(vb);
    }
  }
  return 0;
}

List<int> _versionParts(String version) {
  var v = version.trim();
  if (v.startsWith('v') || v.startsWith('V')) {
    v = v.substring(1);
  }
  v = v.split('+').first.split('-').first;
  if (v.isEmpty) {
    return const [0];
  }
  return v.split('.').map((p) => int.tryParse(p.trim()) ?? 0).toList();
}
