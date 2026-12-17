import 'package:xterm/src/core/input/keys.dart';
import 'package:xterm/src/core/input/keytab/keytab.dart';
import 'package:xterm/src/core/state.dart';
import 'package:xterm/src/core/platform.dart';

/// The key event received from the keyboard, along with the state of the
/// modifier keys and state of the terminal. Typically consumed by the
/// [TerminalInputHandler] to produce a escape sequence that can be recognized
/// by the terminal.
///
/// See also:
/// - [TerminalInputHandler]
class TerminalKeyboardEvent {
  final TerminalKey key;

  final bool shift;

  final bool ctrl;

  final bool alt;

  final TerminalState state;

  final bool altBuffer;

  final TerminalTargetPlatform platform;

  TerminalKeyboardEvent({
    required this.key,
    required this.shift,
    required this.ctrl,
    required this.alt,
    required this.state,
    required this.altBuffer,
    required this.platform,
  });

  TerminalKeyboardEvent copyWith({
    TerminalKey? key,
    bool? shift,
    bool? ctrl,
    bool? alt,
    TerminalState? state,
    bool? altBuffer,
    TerminalTargetPlatform? platform,
  }) {
    return TerminalKeyboardEvent(
      key: key ?? this.key,
      shift: shift ?? this.shift,
      ctrl: ctrl ?? this.ctrl,
      alt: alt ?? this.alt,
      state: state ?? this.state,
      altBuffer: altBuffer ?? this.altBuffer,
      platform: platform ?? this.platform,
    );
  }

  @override
  String toString() {
    return 'TerminalKeyboardEvent(key: $key, shift: $shift, ctrl: $ctrl, alt: $alt, state: $state, altBuffer: $altBuffer, platform: $platform)';
  }
}

/// TerminalInputHandler contains the logic for translating a [TerminalKeyboardEvent]
/// into escape sequences that can be recognized by the terminal.
abstract class TerminalInputHandler {
  /// Translates a [TerminalKeyboardEvent] into an escape sequence. If the event
  /// cannot be translated, null is returned.
  String? call(TerminalKeyboardEvent event);
}

/// A [TerminalInputHandler] that chains multiple handlers together. If any
/// handler returns a non-null value, it is returned. Otherwise, null is
/// returned.
class CascadeInputHandler implements TerminalInputHandler {
  final List<TerminalInputHandler> _handlers;

  const CascadeInputHandler(this._handlers);

  @override
  String? call(TerminalKeyboardEvent event) {
    for (var handler in _handlers) {
      final result = handler(event);
      if (result != null) {
        return result;
      }
    }
    return null;
  }
}

/// The default input handler for the terminal. That is composed of a
/// [KeytabInputHandler], a [CtrlInputHandler], and a [AltInputHandler].
///
/// It's possible to override the default input handler behavior by chaining
/// another input handler before or after the default input handler using
/// [CascadeInputHandler].
///
/// See also:
///  * [CascadeInputHandler]
const defaultInputHandler = CascadeInputHandler([
  EnhancedKeyInputHandler(),
  KeytabInputHandler(),
  CtrlInputHandler(),
  AltInputHandler(),
]);

/// Encodes modified keys for xterm's modifyOtherKeys and Kitty's progressive
/// keyboard protocol. Returning null falls back to the legacy keytab mapping.
class EnhancedKeyInputHandler implements TerminalInputHandler {
  const EnhancedKeyInputHandler();

  @override
  String? call(TerminalKeyboardEvent event) {
    final kitty = event.state.kittyKeyboardFlags;
    if (kitty != 0) {
      final encoded = _encodeKitty(event, kitty);
      if (encoded != null) return encoded;
    }
    final level = event.state.modifyOtherKeys;
    if (level != 0) {
      return _encodeModifyOtherKeys(event, level);
    }
    return null;
  }

  String? _encodeKitty(TerminalKeyboardEvent event, int flags) {
    final reportAll = flags & 8 != 0;
    final disambiguate = flags & 1 != 0;
    final hasAnyModifier = event.shift || event.alt || event.ctrl;

    // Standard functional keys (arrows, Home/End, Insert/Delete, PageUp/Down,
    // F1-F12) use standard CSI functional sequences in the Kitty protocol,
    // never PUA CSI u codepoints.
    if (reportAll || (disambiguate && hasAnyModifier)) {
      final standardFunctional = _encodeKittyStandardFunctional(event);
      if (standardFunctional != null) return standardFunctional;
    }

    final code = _keyCode(event.key);
    if (code == null) return null;

    final functional = code >= 0xE000;
    final legacyControl = event.key == TerminalKey.enter ||
        event.key == TerminalKey.numpadEnter ||
        event.key == TerminalKey.tab ||
        event.key == TerminalKey.backspace;
    final hasCtrlOrAlt = event.ctrl || event.alt;

    // Under Kitty's disambiguate flag (1):
    // - Unmodified Enter/Tab/Backspace stay legacy so a crashed program cannot
    //   lock the user out of a shell, while modified forms (e.g. Shift+Enter,
    //   Ctrl+Enter) use CSI u.
    // - Escape always uses CSI 27 u.
    // - Printable keys use CSI u when Ctrl or Alt is held (Shift alone stays
    //   normal text input).
    final shouldDisambiguate = disambiguate &&
        (event.key == TerminalKey.escape ||
            (legacyControl && hasAnyModifier) ||
            (!functional && !legacyControl && hasCtrlOrAlt) ||
            (functional && hasAnyModifier));
    if (!reportAll && !shouldDisambiguate) {
      return null;
    }
    final encodedModifiers = _modifierBits(event) + 1;
    return encodedModifiers == 1
        ? '\x1b[${code}u'
        : '\x1b[${code};${encodedModifiers}u';
  }

  String? _encodeKittyStandardFunctional(TerminalKeyboardEvent event) {
    final mod = _modifierBits(event) + 1;
    String csiLetter(String suffix) =>
        mod == 1 ? '\x1b[$suffix' : '\x1b[1;$mod$suffix';
    String csiTilde(int number) =>
        mod == 1 ? '\x1b[$number~' : '\x1b[$number;$mod~';

    return switch (event.key) {
      TerminalKey.arrowUp => csiLetter('A'),
      TerminalKey.arrowDown => csiLetter('B'),
      TerminalKey.arrowRight => csiLetter('C'),
      TerminalKey.arrowLeft => csiLetter('D'),
      TerminalKey.home => csiLetter('H'),
      TerminalKey.end => csiLetter('F'),
      TerminalKey.insert => csiTilde(2),
      TerminalKey.delete => csiTilde(3),
      TerminalKey.pageUp => csiTilde(5),
      TerminalKey.pageDown => csiTilde(6),
      TerminalKey.f1 => csiLetter('P'),
      TerminalKey.f2 => csiLetter('Q'),
      TerminalKey.f3 => csiLetter('R'),
      TerminalKey.f4 => csiLetter('S'),
      TerminalKey.f5 => csiTilde(15),
      TerminalKey.f6 => csiTilde(17),
      TerminalKey.f7 => csiTilde(18),
      TerminalKey.f8 => csiTilde(19),
      TerminalKey.f9 => csiTilde(20),
      TerminalKey.f10 => csiTilde(21),
      TerminalKey.f11 => csiTilde(23),
      TerminalKey.f12 => csiTilde(24),
      _ => null,
    };
  }

  String? _encodeModifyOtherKeys(TerminalKeyboardEvent event, int level) {
    final isControlOrSpace = event.key == TerminalKey.enter ||
        event.key == TerminalKey.numpadEnter ||
        event.key == TerminalKey.tab ||
        event.key == TerminalKey.backspace ||
        event.key == TerminalKey.escape ||
        event.key == TerminalKey.space;
    final shouldEncode = switch (level) {
      >= 3 => true,
      2 => event.ctrl || event.alt || (event.shift && isControlOrSpace),
      1 => event.alt ||
          (event.ctrl && event.shift) ||
          (isControlOrSpace && (event.shift || event.ctrl)),
      _ => false,
    };
    if (!shouldEncode) return null;

    final code = _xtermCode(event.key, event.shift);
    if (code == null || code >= 0xE000) return null;

    final modifiers = _modifierBits(event) + 1;
    return '\x1b[27;$modifiers;$code~';
  }

  int _modifierBits(TerminalKeyboardEvent event) {
    var modifiers = 0;
    if (event.shift) modifiers |= 1;
    if (event.alt) modifiers |= 2;
    if (event.ctrl) modifiers |= 4;
    return modifiers;
  }
}

int? _keyCode(TerminalKey key) {
  final index = key.index;
  final a = TerminalKey.keyA.index;
  final z = TerminalKey.keyZ.index;
  if (index >= a && index <= z) return 0x61 + index - a;

  final one = TerminalKey.digit1.index;
  final zero = TerminalKey.digit0.index;
  if (index >= one && index <= zero) {
    return 0x30 + ((index - one + 1) % 10);
  }

  return switch (key) {
    TerminalKey.enter || TerminalKey.numpadEnter => 13,
    TerminalKey.escape => 27,
    TerminalKey.backspace => 127,
    TerminalKey.tab => 9,
    TerminalKey.space => 32,
    TerminalKey.minus => 0x2d,
    TerminalKey.equal => 0x3d,
    TerminalKey.bracketLeft => 0x5b,
    TerminalKey.bracketRight => 0x5d,
    TerminalKey.backslash => 0x5c,
    TerminalKey.semicolon => 0x3b,
    TerminalKey.quote => 0x27,
    TerminalKey.backquote => 0x60,
    TerminalKey.comma => 0x2c,
    TerminalKey.period => 0x2e,
    TerminalKey.slash => 0x2f,
    // Kitty PUA functional key codes (standard arrows/Home/End/Insert/Delete/
    // PageUp/PageDown/F1-F12 keep their CSI/SS3 sequences via KeytabInputHandler).
    TerminalKey.capsLock => 57358,
    TerminalKey.scrollLock => 57359,
    TerminalKey.numLock => 57360,
    TerminalKey.printScreen => 57361,
    TerminalKey.pause => 57362,
    TerminalKey.contextMenu => 57363,
    _ => _functionKeyCode(key),
  };
}

int? _functionKeyCode(TerminalKey key) {
  final index = key.index;
  final f13 = TerminalKey.f13.index;
  final f24 = TerminalKey.f24.index;
  if (index >= f13 && index <= f24) return 57376 + index - f13;
  return null;
}

int? _xtermCode(TerminalKey key, bool shift) {
  final code = _keyCode(key);
  if (code == null || code >= 0xE000) return null;
  if (!shift) return code;

  if (code >= 0x61 && code <= 0x7a) return code - 0x20;
  if (code >= 0x30 && code <= 0x39) {
    const shifted = r')!@#$%^&*(';
    return shifted.codeUnitAt(code - 0x30);
  }
  return switch (code) {
    0x2d => 0x5f,
    0x3d => 0x2b,
    0x5b => 0x7b,
    0x5d => 0x7d,
    0x5c => 0x7c,
    0x3b => 0x3a,
    0x27 => 0x22,
    0x60 => 0x7e,
    0x2c => 0x3c,
    0x2e => 0x3e,
    0x2f => 0x3f,
    _ => code,
  };
}

/// A [TerminalInputHandler] that translates key events according to a keytab
/// file. If no keytab is provided, [Keytab.defaultKeytab] is used.
class KeytabInputHandler implements TerminalInputHandler {
  const KeytabInputHandler([this.keytab]);

  final Keytab? keytab;

  @override
  String? call(TerminalKeyboardEvent event) {
    final keytab = this.keytab ?? Keytab.defaultKeytab;

    final record = keytab.find(
      event.key,
      ctrl: event.ctrl,
      alt: event.alt,
      shift: event.shift,
      newLineMode: event.state.lineFeedMode,
      appCursorKeys: event.state.cursorKeysMode,
      appKeyPad: event.state.appKeypadMode,
      appScreen: event.altBuffer,
      macos: event.platform == TerminalTargetPlatform.macos,
    );

    if (record == null) {
      return null;
    }

    var result = record.action.unescapedValue();
    result = insertModifiers(event, result);
    return result;
  }

  String insertModifiers(TerminalKeyboardEvent event, String action) {
    String? code;

    if (event.shift && event.alt && event.ctrl) {
      code = '8';
    } else if (event.ctrl && event.alt) {
      code = '7';
    } else if (event.shift && event.ctrl) {
      code = '6';
    } else if (event.ctrl) {
      code = '5';
    } else if (event.shift && event.alt) {
      code = '4';
    } else if (event.alt) {
      code = '3';
    } else if (event.shift) {
      code = '2';
    }

    if (code != null) {
      return action.replaceAll('*', code);
    }

    return action;
  }
}

/// A [TerminalInputHandler] that translates ctrl + key events into escape
/// sequences. For example, ctrl + a becomes ^A.
class CtrlInputHandler implements TerminalInputHandler {
  const CtrlInputHandler();

  @override
  String? call(TerminalKeyboardEvent event) {
    if (!event.ctrl || event.shift || event.alt) {
      return null;
    }

    final key = event.key;

    if (key.index >= TerminalKey.keyA.index &&
        key.index <= TerminalKey.keyZ.index) {
      final input = key.index - TerminalKey.keyA.index + 1;
      return String.fromCharCode(input);
    }

    return null;
  }
}

/// A [TerminalInputHandler] that translates alt + key events into escape
/// sequences. For example, alt + a becomes ^[a.
class AltInputHandler implements TerminalInputHandler {
  const AltInputHandler();

  @override
  String? call(TerminalKeyboardEvent event) {
    if (!event.alt || event.ctrl || event.shift) {
      return null;
    }

    if (event.platform == TerminalTargetPlatform.macos) {
      return null;
    }

    final key = event.key;

    if (key.index >= TerminalKey.keyA.index &&
        key.index <= TerminalKey.keyZ.index) {
      final charCode = key.index - TerminalKey.keyA.index + 65;
      final input = [0x1b, charCode];
      return String.fromCharCodes(input);
    }

    return null;
  }
}
