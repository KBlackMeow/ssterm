import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// How a [TerminalView] shows the links in its text.
enum TerminalLinkMode {
  /// Links are not detected.
  disabled,

  /// Every link is underlined.
  underline,

  /// A link is underlined while the mouse is over it.
  underlineOnHover,
}

/// The link under the mouse.
class TerminalLinkHover {
  const TerminalLinkHover({
    required this.url,
    required this.globalPosition,
    required this.modifierPressed,
  });

  final String url;

  /// Where the mouse was when the hover was reported.
  final Offset globalPosition;

  /// True while the key that makes a click open the link is held.
  final bool modifierPressed;
}

/// True on platforms where links are tapped, as there is no key to hold.
bool get terminalLinksOpenOnTap =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS ||
    defaultTargetPlatform == TargetPlatform.fuchsia;

/// True while the key that makes a click open a link is held: Command on macOS,
/// Control elsewhere.
bool get isTerminalLinkModifierPressed =>
    defaultTargetPlatform == TargetPlatform.macOS
        ? HardwareKeyboard.instance.isMetaPressed
        : HardwareKeyboard.instance.isControlPressed;
