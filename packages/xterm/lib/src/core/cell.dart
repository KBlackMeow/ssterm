import 'package:xterm/src/utils/hash_values.dart';

class CellData {
  CellData({
    required this.foreground,
    required this.background,
    required this.flags,
    required this.content,
    this.underlineColor = 0,
  });

  factory CellData.empty() {
    return CellData(
      foreground: 0,
      background: 0,
      flags: 0,
      content: 0,
      underlineColor: 0,
    );
  }

  int foreground;

  int background;

  int flags;

  int content;

  /// Encoded underline color (same CellColor encoding as [foreground]).
  /// Zero means "use foreground color" (default).
  int underlineColor;

  int getHash() {
    return hashValues(foreground, background, flags, content, underlineColor);
  }

  @override
  String toString() {
    return 'CellData{foreground: $foreground, background: $background, flags: $flags, content: $content}';
  }
}

abstract class CellAttr {
  static const bold = 1 << 0;
  static const faint = 1 << 1;
  static const italic = 1 << 2;
  static const underline = 1 << 3;
  static const blink = 1 << 4;
  static const inverse = 1 << 5;
  static const invisible = 1 << 6;
  static const strikethrough = 1 << 7;
  static const overline = 1 << 8;

  /// 3-bit underline style stored in bits 9-11.
  /// 0 = single (default), 1 = single, 2 = double, 3 = curly/wavy,
  /// 4 = dotted, 5 = dashed.
  static const underlineStyleMask = 0x7 << 9;
  static const underlineStyleShift = 9;
}

abstract class CellColor {
  static const valueMask = 0xFFFFFF;

  static const typeShift = 25;
  static const typeMask = 3 << typeShift;

  static const normal = 0 << typeShift;
  static const named = 1 << typeShift;
  static const palette = 2 << typeShift;
  static const rgb = 3 << typeShift;
}

abstract class CellContent {
  static const codepointMask = 0x1fffff;

  /// When set, bits 0..20 hold a 1-based id in [Terminal.graphemes] rather
  /// than a raw Unicode scalar.
  static const graphemeFlag = 1 << 21;

  static const widthShift = 22;
  // static const widthMask = 3 << widthShift;
}
