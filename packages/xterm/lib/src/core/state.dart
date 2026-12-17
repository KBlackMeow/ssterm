import 'package:xterm/src/core/cursor.dart';
import 'package:xterm/src/core/mouse/mode.dart';
import 'package:xterm/src/core/terminal_compat.dart';
import 'package:xterm/src/core/width_policy.dart';

abstract class TerminalState {
  TerminalCompat get compat;

  /// Cell-width semantics (emoji double width, VS16/VS15, ambiguous width)
  /// applied to newly written characters.
  TerminalWidthPolicy get widthPolicy;

  int get viewWidth;

  int get viewHeight;

  CursorStyle get cursor;

  bool get reflowEnabled;

  /* Modes */

  bool get insertMode;

  bool get lineFeedMode;

  /* DEC Private modes */

  bool get cursorKeysMode;

  bool get reverseDisplayMode;

  bool get originMode;

  bool get autoWrapMode;

  MouseMode get mouseMode;

  MouseReportMode get mouseReportMode;

  bool get cursorBlinkMode;

  bool get cursorVisibleMode;

  bool get appKeypadMode;

  bool get reportFocusMode;

  bool get altBufferMouseScrollMode;

  bool get bracketedPasteMode;

  int get kittyKeyboardFlags;

  int get modifyOtherKeys;

  bool get mousePixelMode;

  Map<int, String> get graphemes;

  void markDirtyRow(int row);

  void markDirtyRows(int start, int end);
}
