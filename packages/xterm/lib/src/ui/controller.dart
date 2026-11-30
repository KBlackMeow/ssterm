import 'dart:math' show min;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:xterm/src/base/disposable.dart';
import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/buffer/range.dart';
import 'package:xterm/src/core/buffer/range_block.dart';
import 'package:xterm/src/core/buffer/range_line.dart';
import 'package:xterm/src/ui/pointer_input.dart';
import 'package:xterm/src/ui/selection_mode.dart';
import 'package:xterm/src/utils/circular_buffer.dart';

class TerminalController with ChangeNotifier {
  TerminalController({
    SelectionMode selectionMode = SelectionMode.line,
    PointerInputs pointerInputs =
        const PointerInputs({PointerInput.tap, PointerInput.drag}),
    bool suspendPointerInput = false,
  })  : _selectionMode = selectionMode,
        _pointerInputs = pointerInputs,
        _suspendPointerInputs = suspendPointerInput;

  CellAnchor? _selectionBase;
  CellAnchor? _selectionExtent;

  /// Programs can only rewrite rows that are on screen, at the end of a buffer.
  /// This is more rows than a screen holds, and bounds the cost of checking a
  /// long selection.
  static const _maxCheckedRows = 512;

  /// The extent of the selection and the text under it, as they were selected.
  var _selectedRowCount = 0;
  var _selectedRows = const <_SelectedRow>[];

  SelectionMode get selectionMode => _selectionMode;
  SelectionMode _selectionMode;

  /// The set of pointer events which will be used as mouse input for the terminal.
  PointerInputs get pointerInput => _pointerInputs;
  PointerInputs _pointerInputs;

  /// True if sending pointer events to the terminal is suspended.
  bool get suspendedPointerInputs => _suspendPointerInputs;
  bool _suspendPointerInputs;

  List<TerminalHighlight> get highlights => _highlights;
  final _highlights = <TerminalHighlight>[];

  BufferRange? get selection {
    final base = _selectionBase;
    final extent = _selectionExtent;

    if (base == null || extent == null) {
      return null;
    }

    if (!base.attached || !extent.attached) {
      return null;
    }

    return _createRange(base.offset, extent.offset);
  }

  /// Set selection on the terminal from [base] to [extent]. This method takes
  /// the ownership of [base] and [extent] and will dispose them when the
  /// selection is cleared or changed.
  void setSelection(CellAnchor base, CellAnchor extent, {SelectionMode? mode}) {
    _selectionBase?.dispose();
    _selectionBase = base;

    _selectionExtent?.dispose();
    _selectionExtent = extent;

    if (mode != null) {
      _selectionMode = mode;
    }

    _recordSelectedText();

    notifyListeners();
  }

  BufferRange _createRange(CellOffset begin, CellOffset end) {
    switch (selectionMode) {
      case SelectionMode.line:
        return BufferRangeLine(begin, end);
      case SelectionMode.block:
        return BufferRangeBlock(begin, end);
    }
  }

  /// Controls how the terminal behaves when the user selects a range of text.
  /// The default is [SelectionMode.line]. Setting this to [SelectionMode.block]
  /// enables block selection mode.
  void setSelectionMode(SelectionMode newSelectionMode) {
    // If the new mode is the same as the old mode,
    // nothing has to be changed.
    if (_selectionMode == newSelectionMode) {
      return;
    }
    // Set the new mode.
    _selectionMode = newSelectionMode;
    _recordSelectedText();
    notifyListeners();
  }

  /// Clears the selection if it no longer covers what was selected: either the
  /// text under it has been rewritten, as when a full-screen program scrolls or
  /// redraws, or [lines], the buffer now on screen, is a different one. Text
  /// that only moves, taking its lines with it, stays selected.
  void clearSelectionIfChanged(IndexAwareCircularBuffer<BufferLine> lines) {
    final range = selection;
    if (range == null) return;
    if (!identical(_selectionBase!.line!.owner, lines) ||
        _rowCount(range) != _selectedRowCount ||
        _selectedRows.any((row) => row.hasChanged)) {
      clearSelection();
    }
  }

  void _recordSelectedText() {
    final range = selection;
    final lines = _selectionBase?.line?.owner;
    if (range == null || lines == null) {
      _selectedRows = const [];
      return;
    }

    _selectedRowCount = _rowCount(range);
    final firstChecked = lines.length - _maxCheckedRows;
    _selectedRows = [
      for (final segment in range.toSegments())
        if (segment.line >= firstChecked && segment.line < lines.length)
          _SelectedRow(
            lines[segment.line] as BufferLine,
            segment.start ?? 0,
            segment.end,
          ),
    ];
  }

  static int _rowCount(BufferRange range) {
    final normalized = range.normalized;
    return normalized.end.y - normalized.begin.y + 1;
  }

  /// Clears the current selection.
  void clearSelection() {
    _clearSelectionAnchors();
    notifyListeners();
  }

  /// Clears selection ownership without notifying listeners.
  ///
  /// This is intended for teardown paths where the render tree is about to be
  /// removed and scheduling another repaint/layout for the old selection can
  /// race with widget disposal.
  void disposeSelection() {
    _clearSelectionAnchors();
  }

  void _clearSelectionAnchors() {
    _selectionBase?.dispose();
    _selectionBase = null;
    _selectionExtent?.dispose();
    _selectionExtent = null;
  }

  // Select which type of pointer events are send to the terminal.
  void setPointerInputs(PointerInputs pointerInput) {
    _pointerInputs = pointerInput;
    notifyListeners();
  }

  // Toggle sending pointer events to the terminal.
  void setSuspendPointerInput(bool suspend) {
    _suspendPointerInputs = suspend;
    notifyListeners();
  }

  // Returns true if this type of PointerInput should be send to the Terminal.
  @internal
  bool shouldSendPointerInput(PointerInput pointerInput) {
    // Always return false if pointer input is suspended.
    return _suspendPointerInputs
        ? false
        : _pointerInputs.inputs.contains(pointerInput);
  }

  /// Creates a new highlight on the terminal from [p1] to [p2] with the given
  /// [color]. The highlight will be removed when the returned object is
  /// disposed.
  TerminalHighlight highlight({
    required CellAnchor p1,
    required CellAnchor p2,
    required Color color,
  }) {
    final highlight = TerminalHighlight(
      this,
      p1: p1,
      p2: p2,
      color: color,
    );

    _highlights.add(highlight);
    notifyListeners();

    highlight.registerCallback(() {
      _highlights.remove(highlight);
      notifyListeners();
    });

    return highlight;
  }

  @override
  void dispose() {
    disposeSelection();
    for (final highlight in List<TerminalHighlight>.of(_highlights)) {
      highlight._disposeFromOwner();
    }
    _highlights.clear();
    super.dispose();
  }
}

/// The selected part of one line, and the text it held when selected.
class _SelectedRow {
  _SelectedRow(this.line, this.start, this.end) {
    _text = _read();
  }

  final BufferLine line;
  final int start;

  /// Null for the end of the line.
  final int? end;

  late final List<int> _text;

  bool get hasChanged => !line.attached || !listEquals(_read(), _text);

  /// The characters in the cells. Styles are left out, a blank cell reads the
  /// same as a space, and trailing blanks are dropped.
  List<int> _read() {
    final limit = min(end ?? line.length, line.length);
    final text = <int>[];
    var length = 0;
    for (var i = start; i < limit; i++) {
      final codePoint = line.getCodePoint(i);
      text.add(codePoint == 0x20 ? 0 : codePoint);
      if (text.last != 0) length = text.length;
    }
    return text..length = length;
  }
}

class TerminalHighlight with Disposable {
  final TerminalController owner;

  final CellAnchor p1;

  final CellAnchor p2;

  final Color color;

  TerminalHighlight(
    this.owner, {
    required this.p1,
    required this.p2,
    required this.color,
  });

  /// Returns the range of the highlight. May be null if the anchors that
  /// define the highlight are not attached to the terminal.
  BufferRange? get range {
    if (!p1.attached || !p2.attached) {
      return null;
    }
    return BufferRangeLine(p1.offset, p2.offset);
  }

  @override
  void dispose() {
    p1.dispose();
    p2.dispose();
    super.dispose();
  }

  void _disposeFromOwner() {
    p1.dispose();
    p2.dispose();
  }
}
