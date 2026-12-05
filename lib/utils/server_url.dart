/// 服务器地址规范化唯一入口。
///
/// 登录页、设置页、API 层、版本缓存键都必须走这里，避免同一服务器
/// 因尾斜杠、大小写 scheme、裸 IP 等形态差异被当成多个服务器，
/// 也避免把私网 http 地址误升 https 导致自部署 Memos 连不上
/// （Issue #19）。
library;

/// 规范化结果：[url] 为可直接拼接 API 路径的 baseUrl（无尾斜杠、
/// 无 query/fragment）；[isCleartext] 表示最终走明文 http，
/// 调用方应据此提示风险（凭据与笔记内容明文传输）。
class NormalizedServerUrl {
  const NormalizedServerUrl({required this.url, required this.isCleartext});

  final String url;
  final bool isCleartext;

  @override
  String toString() => url;
}

/// 规范化用户填写的服务器地址。
///
/// 规则：
/// - 裸私网/回环/链路本地 IP、localhost、.local/.lan/.home/.internal
///   等内网主机名默认补 `http://`（自部署 Memos 绝大多数是 http）；
/// - 裸公网域名/IP 默认补 `https://`；
/// - 已写明 scheme 的尊重原样（仅归一大小写），不擅自升降级；
/// - 剥全部尾斜杠，保留子路径（反向代理挂在 /memos 下等场景）；
/// - IPv6 方括号保留；query/fragment 剥离（baseUrl 不应携带）；
/// - 空串、无主机名、非 http(s) scheme 抛 [FormatException]。
NormalizedServerUrl normalizeServerUrl(String input) {
  var raw = input.trim();
  if (raw.isEmpty) {
    throw const FormatException('服务器地址为空');
  }

  final schemeMatch = RegExp('^([a-zA-Z][a-zA-Z0-9+.-]*)://').firstMatch(raw);
  String? scheme;
  if (schemeMatch != null) {
    scheme = schemeMatch.group(1)!.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw FormatException('不支持的协议: $scheme（仅支持 http/https）');
    }
    raw = raw.substring(schemeMatch.end);
  }

  // 剥离 query/fragment：baseUrl 携带它们只会拼出坏路径。
  final queryIndex = raw.indexOf(RegExp('[?#]'));
  if (queryIndex != -1) {
    raw = raw.substring(0, queryIndex);
  }

  // 剥全部尾斜杠（http://ip:5230// 曾拼出 //api/v1/...）。
  while (raw.endsWith('/')) {
    raw = raw.substring(0, raw.length - 1);
  }
  if (raw.isEmpty) {
    throw const FormatException('服务器地址缺少主机名');
  }

  // 主机部分 = 第一个 / 之前；子路径原样保留。
  final slashIndex = raw.indexOf('/');
  final authority = slashIndex == -1 ? raw : raw.substring(0, slashIndex);
  final path = slashIndex == -1 ? '' : raw.substring(slashIndex);
  final host = _hostOfAuthority(authority);
  if (host.isEmpty) {
    throw const FormatException('服务器地址缺少主机名');
  }

  scheme ??= isPrivateOrLocalHost(host) ? 'http' : 'https';
  return NormalizedServerUrl(
    url: '$scheme://$authority$path',
    isCleartext: scheme == 'http',
  );
}

/// 从 authority（host[:port] / [ipv6][:port] / user@host）提取主机名。
String _hostOfAuthority(String authority) {
  var rest = authority;
  final atIndex = rest.lastIndexOf('@');
  if (atIndex != -1) {
    rest = rest.substring(atIndex + 1);
  }
  if (rest.startsWith('[')) {
    final close = rest.indexOf(']');
    return close == -1 ? rest : rest.substring(1, close);
  }
  final colon = rest.indexOf(':');
  return colon == -1 ? rest : rest.substring(0, colon);
}

/// 是否私网/回环/链路本地/内网主机名——这类地址默认 http，
/// 且是明文放行（cleartext/ATS 例外）应限定的范围。
bool isPrivateOrLocalHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' ||
      h.endsWith('.local') ||
      h.endsWith('.lan') ||
      h.endsWith('.home') ||
      h.endsWith('.internal') ||
      h.endsWith('.intranet')) {
    return true;
  }
  // IPv6：回环、链路本地 fe80::/10、唯一本地 fc00::/7
  if (h.contains(':')) {
    return h == '::1' ||
        h.startsWith('fe8') ||
        h.startsWith('fe9') ||
        h.startsWith('fea') ||
        h.startsWith('feb') ||
        h.startsWith('fc') ||
        h.startsWith('fd');
  }
  final parts = h.split('.');
  if (parts.length == 4) {
    final octets = parts.map(int.tryParse).toList();
    if (octets.every((o) => o != null && o >= 0 && o <= 255)) {
      final a = octets[0]!;
      final b = octets[1]!;
      return a == 10 || // 10.0.0.0/8
          a == 127 || // 回环
          (a == 172 && b >= 16 && b <= 31) || // 172.16.0.0/12
          (a == 192 && b == 168) || // 192.168.0.0/16
          (a == 169 && b == 254) || // 链路本地
          (a == 100 && b >= 64 && b <= 127); // CGNAT 100.64.0.0/10（Tailscale 等）
    }
  }
  // 无点主机名（如 nas、memos）几乎必然是内网。
  return !h.contains('.');
}
