/// 终端链接的应用层交互：悬停提示、移动端操作面板、打开前确认和调起浏览器。
/// 链接的识别、绘制和点击判定在 `packages/xterm` 中完成。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'frosted_glass.dart';

const _kFg = Color(0xFFD4D4D4);
const _kFgDim = Color(0xFF8E8E8E);
const _kWarning = Color(0xFFE5C07B);

/// 提示和面板中单条地址最多显示的字符数；超出时省略路径中间部分。
const _kMaxUrlLength = 96;

/// 把地址交给系统打开；返回是否成功。
typedef TerminalUrlLauncher = Future<bool> Function(Uri url);

Future<bool> launchInBrowser(Uri url) =>
    launchUrl(url, mode: LaunchMode.externalApplication);

/// 缩短过长的地址用于显示。协议和主机部分始终完整保留，只省略其后内容的中间段。
String elideTerminalUrl(String url, {int maxLength = _kMaxUrlLength}) {
  if (url.length <= maxLength) return url;
  final authorityStart = url.indexOf('://') + 3;
  var authorityEnd = url.indexOf(RegExp(r'[/?#]'), authorityStart);
  if (authorityEnd < 0) authorityEnd = url.length;

  final head = url.substring(0, authorityEnd);
  final rest = url.substring(authorityEnd);
  final room = maxLength - head.length - 1;
  if (room >= rest.length) return url;
  if (room < 8) return rest.isEmpty ? head : '$head/…';
  final front = room ~/ 2;
  return '$head${rest.substring(0, front)}…'
      '${rest.substring(rest.length - (room - front))}';
}

/// 地址带有 `user@` 部分时返回实际访问的主机名，否则返回 null。
/// 这种写法容易让人把 `@` 之前的内容误认成目标网站。
String? disguisedTerminalLinkHost(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.userInfo.isEmpty) return null;
  return uri.host;
}

/// 用系统浏览器打开 [url]。只放行 http 和 https，失败时给出提示。
Future<void> openTerminalLink(
  BuildContext context,
  String url, {
  TerminalUrlLauncher launcher = launchInBrowser,
}) async {
  final uri = Uri.tryParse(url);
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) return;

  var opened = false;
  try {
    opened = await launcher(uri);
  } catch (e) {
    debugPrint('Could not open terminal link: $e');
  }
  if (opened || !context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(content: Text('Could not open ${elideTerminalUrl(url)}')),
  );
}

/// 桌面端打开链接：地址带 `user@` 部分时先让用户确认实际主机名。
Future<void> confirmAndOpenTerminalLink(
  BuildContext context,
  String url, {
  TerminalUrlLauncher launcher = launchInBrowser,
}) async {
  final host = disguisedTerminalLinkHost(url);
  if (host != null) {
    final confirmed = await _showDisguisedLinkDialog(context, url, host);
    if (!confirmed || !context.mounted) return;
  }
  await openTerminalLink(context, url, launcher: launcher);
}

Future<bool> _showDisguisedLinkDialog(
  BuildContext context,
  String url,
  String host,
) async {
  final colors = AppColors.maybeOf(context);
  final theme = Theme.of(context);
  final fg = colors?.foreground ?? _kFg;
  final dim = colors?.foregroundDim ?? _kFgDim;

  final confirmed = await showDialog<bool>(
    context: context,
    useRootNavigator: true,
    barrierColor: const Color(0x66000000),
    builder: (ctx) => Theme(
      data: theme,
      child: Dialog(
        backgroundColor: Colors.transparent,
        child: SizedBox(
          width: 420,
          child: PopupSurface(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Open Link?',
                    style: TextStyle(
                      color: fg,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 12),
                  _HostWarning(host: host),
                  const SizedBox(height: 10),
                  Text(
                    elideTerminalUrl(url),
                    style: TextStyle(color: dim, fontSize: 12, height: 1.45),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(false),
                        child: Text('Cancel', style: TextStyle(color: dim)),
                      ),
                      const SizedBox(width: 8),
                      ElevatedButton(
                        onPressed: () => Navigator.of(ctx).pop(true),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2472C8),
                          foregroundColor: Colors.white,
                        ),
                        child: const Text('Open'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return confirmed ?? false;
}

/// 移动端点击链接后弹出的“打开 / 复制”面板。
Future<void> showTerminalLinkSheet(
  BuildContext context,
  String url, {
  TerminalUrlLauncher launcher = launchInBrowser,
}) async {
  final colors = AppColors.maybeOf(context);
  final theme = Theme.of(context);
  final fg = colors?.foreground ?? _kFg;
  final dim = colors?.foregroundDim ?? _kFgDim;
  final host = disguisedTerminalLinkHost(url);

  final action = await showModalBottomSheet<String>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (ctx) {
      Widget action(IconData icon, String label, String value) => ListTile(
        leading: Icon(icon, size: 18, color: dim),
        title: Text(label, style: TextStyle(color: fg, fontSize: 14)),
        onTap: () => Navigator.of(ctx).pop(value),
      );

      return Theme(
        data: theme,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: PopupSurface(
              backdropBlur: 20,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                    child: Text(
                      elideTerminalUrl(url),
                      style: TextStyle(color: dim, fontSize: 12, height: 1.45),
                    ),
                  ),
                  if (host != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: _HostWarning(host: host),
                    ),
                  action(Icons.open_in_browser, 'Open Link', 'open'),
                  action(Icons.content_copy, 'Copy Link', 'copy'),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  if (action == 'copy') {
    await Clipboard.setData(ClipboardData(text: url));
  } else if (action == 'open' && context.mounted) {
    await openTerminalLink(context, url, launcher: launcher);
  }
}

class _HostWarning extends StatelessWidget {
  const _HostWarning({required this.host});

  final String host;

  @override
  Widget build(BuildContext context) {
    return Text(
      'This link goes to $host',
      style: const TextStyle(
        color: _kWarning,
        fontSize: 13,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}

/// 鼠标悬停提示：完整地址（过长时省略）和打开方式。自身不响应指针事件。
class TerminalLinkTooltip extends StatelessWidget {
  const TerminalLinkTooltip({
    super.key,
    required this.url,
    required this.anchor,
  });

  final String url;

  /// 提示要靠近的位置，使用父级 [Stack] 的坐标。
  final Offset anchor;

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.maybeOf(context);
    final key = defaultTargetPlatform == TargetPlatform.macOS ? '⌘' : 'Ctrl';
    return Positioned.fill(
      child: IgnorePointer(
        child: CustomSingleChildLayout(
          delegate: _NearPointerDelegate(anchor),
          child: PopupSurface(
            radius: 6,
            backdropBlur: 20,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    elideTerminalUrl(url),
                    style: TextStyle(
                      color: colors?.foreground ?? _kFg,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '$key+Click to open',
                    style: TextStyle(
                      color: colors?.foregroundDim ?? _kFgDim,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 默认放在指针下方，空间不足时翻到上方，并限制在终端区域内。
class _NearPointerDelegate extends SingleChildLayoutDelegate {
  const _NearPointerDelegate(this.anchor);

  final Offset anchor;

  static const _margin = 6.0;
  static const _gap = 18.0;
  static const _maxWidth = 480.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final width = (constraints.maxWidth - _margin * 2).clamp(0.0, _maxWidth);
    return BoxConstraints(maxWidth: width, maxHeight: constraints.maxHeight);
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    double within(double value, double max) =>
        value.clamp(_margin, max < _margin ? _margin : max);

    var top = anchor.dy + _gap;
    if (top + childSize.height + _margin > size.height) {
      top = anchor.dy - _gap / 2 - childSize.height;
    }
    return Offset(
      within(anchor.dx, size.width - childSize.width - _margin),
      within(top, size.height - childSize.height - _margin),
    );
  }

  @override
  bool shouldRelayout(_NearPointerDelegate oldDelegate) =>
      anchor != oldDelegate.anchor;
}
