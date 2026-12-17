//! A deliberately small, dependency-free terminal data core.
//!
//! Flutter remains responsible for painting, selection and input. This crate
//! owns byte-oriented parsing and the hot screen/scrollback mutation path so
//! those operations can be profiled and evolved independently from the UI.

use std::cmp::{max, min};
use std::collections::HashMap;
use std::ffi::CString;
use std::os::raw::c_char;

mod generated_width_table;

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
#[repr(C)]
pub struct TerminalUpdate {
    pub dirty_row_start: u32,
    pub dirty_row_end: u32,
    pub cursor_col: u32,
    pub cursor_row: u32,
    pub bell_count: u32,
    pub title_changed: u32,
    pub working_directory_changed: u32,
}

/// One renderer-facing screen cell. Its field layout mirrors xterm's cell
/// data, allowing Flutter to compare native and Dart buffers cell-for-cell.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct TerminalCell {
    pub codepoint: u32,
    pub foreground: u32,
    pub background: u32,
    pub attributes: u32,
    pub underline_color: u32,
    pub width: u8,
    pub reserved: [u8; 3],
}

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
#[repr(C)]
pub struct TerminalSnapshot {
    pub columns: u32,
    pub rows: u32,
    pub scrollback_rows: u32,
    pub cursor_col: u32,
    pub cursor_row: u32,
    pub using_alternate_screen: u32,
    pub mode_flags: u32,
    pub mouse_mode: u32,
    pub mouse_report_mode: u32,
    pub cursor_shape: u32,
    pub generation: u64,
    pub scrollback_sequence: u64,
    pub history_epoch: u64,
}

/// Semantic shell command boundary recorded from OSC 133 / 633 markers.
/// Row fields are relative to the start of the current retained buffer
/// (scrollback + visible screen), or -1 when unset or scrolled out.
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
#[repr(C)]
pub struct ShellCommandMark {
    pub prompt_row: i64,
    pub command_row: i64,
    pub output_row: i64,
    pub end_row: i64,
    pub exit_code: i32,
    pub has_exit_code: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct StoredShellMark {
    prompt_abs: Option<u64>,
    command_abs: Option<u64>,
    output_abs: Option<u64>,
    end_abs: Option<u64>,
    exit_code: Option<i32>,
}

const MAX_SHELL_MARKS: usize = 256;

const MODE_INSERT: u32 = 1 << 0;
const MODE_LINE_FEED: u32 = 1 << 1;
const MODE_CURSOR_KEYS: u32 = 1 << 2;
const MODE_REVERSE_DISPLAY: u32 = 1 << 3;
const MODE_ORIGIN: u32 = 1 << 4;
const MODE_AUTO_WRAP: u32 = 1 << 5;
const MODE_CURSOR_BLINK: u32 = 1 << 6;
const MODE_CURSOR_VISIBLE: u32 = 1 << 7;
const MODE_APP_KEYPAD: u32 = 1 << 8;
const MODE_REPORT_FOCUS: u32 = 1 << 9;
const MODE_ALT_MOUSE_SCROLL: u32 = 1 << 10;
const MODE_BRACKETED_PASTE: u32 = 1 << 11;
const MODE_SYNCHRONIZED_OUTPUT: u32 = 1 << 12;

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
struct CursorStyle {
    foreground: u32,
    background: u32,
    attributes: u32,
    underline_color: u32,
}

const MAX_STRING_BYTES: usize = 1 << 20;
const MAX_CSI_BYTES: usize = 4096;
const MAX_CSI_PARAMS: usize = 64;

const ATTR_BOLD: u32 = 1 << 0;
const ATTR_FAINT: u32 = 1 << 1;
const ATTR_ITALIC: u32 = 1 << 2;
const ATTR_UNDERLINE: u32 = 1 << 3;
const ATTR_BLINK: u32 = 1 << 4;
const ATTR_INVERSE: u32 = 1 << 5;
const ATTR_INVISIBLE: u32 = 1 << 6;
const ATTR_STRIKETHROUGH: u32 = 1 << 7;
const ATTR_OVERLINE: u32 = 1 << 8;
const CELL_PROTECTED: u8 = 1;
/// Hyperlink ids occupy packed attribute bits 12-23, above the underline
/// style (bits 9-11) and below the row metadata (bits 24-31).
const HYPERLINK_SHIFT: u32 = 12;
const HYPERLINK_MASK: u32 = 0xfff << HYPERLINK_SHIFT;
const MAX_HYPERLINKS: usize = 0xfff;
/// Bit 21 of `TerminalCell::codepoint` marks a 1-based id into `graphemes`
/// (bits 0-20) rather than a raw Unicode scalar. Bits 22-23 remain cell width.
const GRAPHEME_FLAG: u32 = 1 << 21;
const CODEPOINT_MASK: u32 = 0x1f_ffff;
const MAX_GRAPHEMES: usize = 0x1f_ffff;
const MAX_GRAPHEME_CHARS: usize = 32;
const COLOR_NAMED: u32 = 1 << 25;
const COLOR_PALETTE: u32 = 2 << 25;
const COLOR_RGB: u32 = 3 << 25;

#[derive(Clone, Copy, PartialEq, Eq)]
enum ParseState {
    Ground,
    Escape,
    Csi,
    Osc,
    OscEscape,
    Dcs,
    DcsEscape,
    /// APC, PM, and SOS are application-private strings. In particular,
    /// Claude Code emits Kitty graphics as `ESC _ G … ESC \\`; SSTerm does
    /// not render those graphics, but must consume the whole payload instead
    /// of letting its base64/text parameters corrupt the terminal grid.
    IgnoreString,
    IgnoreStringEscape,
    CharsetG0,
    CharsetG1,
    EscapeHash,
    EscapeIgnore,
}

pub struct TerminalCore {
    columns: usize,
    rows: usize,
    cursor_col: usize,
    cursor_row: usize,
    margin_top: usize,
    margin_bottom: usize,
    cells: Vec<TerminalCell>,
    alt_cells: Vec<TerminalCell>,
    screen_head: usize,
    alt_screen_head: usize,
    using_alt: bool,
    alt_cursor_col: usize,
    alt_cursor_row: usize,
    // DECSC/SCORC keep one saved-cursor slot per screen, like xterm and
    // iTerm2. The active slot is swapped with the inactive one whenever the
    // buffers switch; otherwise a save inside the alternate screen would
    // replace the position `?1049l` must restore on the main screen.
    saved_cursor_col: usize,
    saved_cursor_row: usize,
    saved_cursor_style: CursorStyle,
    saved_g0_dec_graphics: bool,
    saved_g1_dec_graphics: bool,
    saved_use_g1_charset: bool,
    saved_origin_mode: bool,
    saved_protected_mode: bool,
    alt_saved_cursor_col: usize,
    alt_saved_cursor_row: usize,
    alt_saved_cursor_style: CursorStyle,
    alt_saved_g0_dec_graphics: bool,
    alt_saved_g1_dec_graphics: bool,
    alt_saved_use_g1_charset: bool,
    alt_saved_origin_mode: bool,
    alt_saved_protected_mode: bool,
    tab_stops: Vec<bool>,
    scrollback: Vec<TerminalCell>,
    scrollback_head: usize,
    scrollback_len: usize,
    max_scrollback_rows: usize,
    state: ParseState,
    params: Vec<u16>,
    csi_raw: Vec<u8>,
    csi_prefix: u8,
    csi_intermediate: u8,
    osc: Vec<u8>,
    dcs: Vec<u8>,
    utf8: Vec<u8>,
    cursor_style: CursorStyle,
    auto_wrap: bool,
    insert_mode: bool,
    line_feed_mode: bool,
    cursor_keys_mode: bool,
    reverse_display_mode: bool,
    origin_mode: bool,
    cursor_blink_mode: bool,
    cursor_visible_mode: bool,
    // DECSCA: characters written while set are skipped by selective erase.
    protected_mode: bool,
    app_keypad_mode: bool,
    report_focus_mode: bool,
    alt_buffer_mouse_scroll_mode: bool,
    bracketed_paste_mode: bool,
    synchronized_output_mode: bool,
    kitty_keyboard_flags: u32,
    kitty_keyboard_stack: Vec<u32>,
    modify_other_keys: u8,
    alt_kitty_keyboard_flags: u32,
    alt_kitty_keyboard_stack: Vec<u32>,
    alt_modify_other_keys: u8,
    mouse_mode: u32,
    mouse_report_mode: u32,
    mouse_pixel_mode: bool,
    cursor_shape: u32,
    g0_dec_graphics: bool,
    g1_dec_graphics: bool,
    use_g1_charset: bool,
    // Last graphic character written, repeated by CSI Ps b (REP).
    preceding_codepoint: u32,
    response: Vec<u8>,
    // Base64 text a program asked to place on the host clipboard (OSC 52).
    clipboard: Vec<u8>,
    notification: Vec<u8>,
    background_rgb: u32,
    foreground_rgb: u32,
    palette_overrides: [u32; 256],
    foreground_override: u32,
    background_override: u32,
    cursor_override: u32,
    color_epoch: u64,
    width_legacy: bool,
    ambiguous_double_width: bool,
    title: CString,
    title_stack: Vec<CString>,
    // OSC 8 links are stored once and referenced by id from cells.
    hyperlinks: Vec<String>,
    hyperlink_ids: HashMap<String, u16>,
    active_hyperlink: u16,
    hyperlink_epoch: u64,
    // Combining marks / ZWJ / variation selector clusters interned by 1-based id.
    graphemes: Vec<String>,
    grapheme_ids: HashMap<String, u32>,
    grapheme_epoch: u64,
    shell_marks: Vec<StoredShellMark>,
    shell_marks_epoch: u64,
    working_directory: CString,
    bells: u32,
    dirty_start: usize,
    dirty_end: usize,
    title_changed: bool,
    cwd_changed: bool,
    generation: u64,
    // Per-row revisions survive feed() resetting its per-call update. Each
    // renderer keeps its own acknowledged revisions in caller-owned memory.
    render_revision: u64,
    row_revisions: Vec<u64>,
    scrollback_sequence: u64,
    history_epoch: u64,
}

impl TerminalCore {
    pub fn new(columns: usize, rows: usize) -> Self {
        Self::with_scrollback(columns, rows, 1000)
    }

    pub fn with_scrollback(columns: usize, rows: usize, max_scrollback_rows: usize) -> Self {
        let columns = max(columns, 1);
        let rows = max(rows, 1);
        Self {
            columns,
            rows,
            cursor_col: 0,
            cursor_row: 0,
            margin_top: 0,
            margin_bottom: rows - 1,
            cells: vec![TerminalCell::default(); columns * rows],
            alt_cells: vec![TerminalCell::default(); columns * rows],
            screen_head: 0,
            alt_screen_head: 0,
            using_alt: false,
            alt_cursor_col: 0,
            alt_cursor_row: 0,
            saved_cursor_col: 0,
            saved_cursor_row: 0,
            saved_cursor_style: CursorStyle::default(),
            saved_g0_dec_graphics: false,
            saved_g1_dec_graphics: false,
            saved_use_g1_charset: false,
            saved_origin_mode: false,
            saved_protected_mode: false,
            alt_saved_cursor_col: 0,
            alt_saved_cursor_row: 0,
            alt_saved_cursor_style: CursorStyle::default(),
            alt_saved_g0_dec_graphics: false,
            alt_saved_g1_dec_graphics: false,
            alt_saved_use_g1_charset: false,
            alt_saved_origin_mode: false,
            alt_saved_protected_mode: false,
            tab_stops: (0..columns).map(|column| column % 8 == 0).collect(),
            scrollback: vec![TerminalCell::default(); columns.saturating_mul(max_scrollback_rows)],
            scrollback_head: 0,
            scrollback_len: 0,
            max_scrollback_rows,
            state: ParseState::Ground,
            params: Vec::with_capacity(8),
            csi_raw: Vec::with_capacity(32),
            csi_prefix: 0,
            csi_intermediate: 0,
            osc: Vec::with_capacity(64),
            dcs: Vec::with_capacity(64),
            utf8: Vec::with_capacity(4),
            cursor_style: CursorStyle::default(),
            auto_wrap: true,
            insert_mode: false,
            line_feed_mode: false,
            cursor_keys_mode: false,
            reverse_display_mode: false,
            origin_mode: false,
            cursor_blink_mode: false,
            cursor_visible_mode: true,
            protected_mode: false,
            app_keypad_mode: false,
            report_focus_mode: false,
            alt_buffer_mouse_scroll_mode: false,
            bracketed_paste_mode: false,
            synchronized_output_mode: false,
            kitty_keyboard_flags: 0,
            kitty_keyboard_stack: Vec::new(),
            modify_other_keys: 0,
            alt_kitty_keyboard_flags: 0,
            alt_kitty_keyboard_stack: Vec::new(),
            alt_modify_other_keys: 0,
            mouse_mode: 0,
            mouse_report_mode: 0,
            mouse_pixel_mode: false,
            cursor_shape: 0,
            g0_dec_graphics: false,
            g1_dec_graphics: false,
            use_g1_charset: false,
            preceding_codepoint: 0,
            response: Vec::with_capacity(128),
            clipboard: Vec::new(),
            notification: Vec::new(),
            background_rgb: 0x1e1e1e,
            foreground_rgb: 0xcccccc,
            palette_overrides: [u32::MAX; 256],
            foreground_override: u32::MAX,
            background_override: u32::MAX,
            cursor_override: u32::MAX,
            color_epoch: 0,
            width_legacy: false,
            ambiguous_double_width: false,
            title: CString::default(),
            title_stack: Vec::new(),
            hyperlinks: Vec::new(),
            hyperlink_ids: HashMap::new(),
            active_hyperlink: 0,
            hyperlink_epoch: 0,
            graphemes: Vec::new(),
            grapheme_ids: HashMap::new(),
            grapheme_epoch: 0,
            shell_marks: Vec::new(),
            shell_marks_epoch: 0,
            working_directory: CString::default(),
            bells: 0,
            dirty_start: rows,
            dirty_end: 0,
            title_changed: false,
            cwd_changed: false,
            generation: 0,
            render_revision: 1,
            row_revisions: vec![1; rows],
            scrollback_sequence: 0,
            history_epoch: 0,
        }
    }

    fn reset_update(&mut self) {
        self.dirty_start = self.rows;
        self.dirty_end = 0;
        self.bells = 0;
        self.title_changed = false;
        self.cwd_changed = false;
    }

    fn commit_render_damage(&mut self) {
        self.row_revisions.resize(self.rows, 0);
        if self.dirty_start < self.rows {
            self.render_revision = self.render_revision.wrapping_add(1);
            // Zero means an uninitialized consumer row.
            if self.render_revision == 0 {
                self.render_revision = 1;
            }
            self.row_revisions[self.dirty_start..=self.dirty_end].fill(self.render_revision);
        }
    }

    fn mark_dirty(&mut self, row: usize) {
        self.dirty_start = min(self.dirty_start, row);
        self.dirty_end = max(self.dirty_end, row);
    }

    fn index(&self, row: usize, col: usize) -> usize {
        ((self.screen_head + row) % self.rows) * self.columns + col
    }

    fn scroll_up_region(&mut self, top: usize, bottom: usize) {
        // A scroll region that begins at the first screen row still scrolls
        // content out of the terminal and into history, even when its bottom
        // edge is above the last screen row. Inline TUIs such as Codex rely on
        // this to insert finalized transcript rows above a live composer.
        if top == 0 && !self.using_alt && self.max_scrollback_rows > 0 {
            let row = if self.scrollback_len < self.max_scrollback_rows {
                let row = (self.scrollback_head + self.scrollback_len) % self.max_scrollback_rows;
                self.scrollback_len += 1;
                row
            } else {
                let row = self.scrollback_head;
                self.scrollback_head = (self.scrollback_head + 1) % self.max_scrollback_rows;
                row
            };
            let offset = row * self.columns;
            let first = self.index(0, 0);
            self.scrollback[offset..offset + self.columns]
                .copy_from_slice(&self.cells[first..first + self.columns]);
            // Record how many rows stay in place below the region, so that a
            // renderer can scroll its own copy of the screen the same way.
            self.scrollback[offset].reserved[1] = min(self.rows - 1 - bottom, 127) as u8;
            self.scrollback_sequence = self.scrollback_sequence.wrapping_add(1);
        }
        if top == 0 && bottom == self.rows - 1 {
            self.screen_head = (self.screen_head + 1) % self.rows;
        } else {
            for row in top..bottom {
                for column in 0..self.columns {
                    let destination = self.index(row, column);
                    let source = self.index(row + 1, column);
                    self.cells.swap(destination, source);
                }
            }
        }
        let begin = self.index(bottom, 0);
        self.cells[begin..begin + self.columns].fill(TerminalCell::default());
        self.dirty_start = min(self.dirty_start, top);
        self.dirty_end = max(self.dirty_end, bottom);
    }

    fn scroll_down_region(&mut self, top: usize, bottom: usize) {
        if top > bottom {
            return;
        }
        if top == 0 && bottom == self.rows - 1 {
            self.screen_head = (self.screen_head + self.rows - 1) % self.rows;
        } else if top < bottom {
            for row in (top + 1..=bottom).rev() {
                for column in 0..self.columns {
                    let destination = self.index(row, column);
                    let source = self.index(row - 1, column);
                    self.cells.swap(destination, source);
                }
            }
        }
        let begin = self.index(top, 0);
        self.cells[begin..begin + self.columns].fill(TerminalCell::default());
        self.dirty_start = min(self.dirty_start, top);
        self.dirty_end = max(self.dirty_end, bottom);
    }

    fn line_feed(&mut self) {
        if self.cursor_row == self.margin_bottom {
            self.scroll_up_region(self.margin_top, self.margin_bottom);
        } else {
            self.cursor_row = min(self.cursor_row + 1, self.rows - 1);
        }
        self.mark_dirty(self.cursor_row);
    }

    fn reverse_index(&mut self) {
        if self.cursor_row == self.margin_top {
            self.scroll_down_region(self.margin_top, self.margin_bottom);
        } else {
            self.cursor_row = self.cursor_row.saturating_sub(1);
            self.mark_dirty(self.cursor_row);
        }
    }

    fn align_screen(&mut self) {
        let cell = self.styled_cell(u32::from(b'E'), 1);
        self.cells.fill(cell);
        self.cursor_col = 0;
        self.cursor_row = 0;
        self.mark_all_dirty();
    }

    fn put_char(&mut self, value: char) {
        let value = self.translate_charset(value);
        if matches!(value, '\u{fe0e}' | '\u{fe0f}') {
            self.apply_variation_selector(value);
            return;
        }
        // Wide glyphs deliberately occupy two cells in this initial ABI. The
        // second cell is a space so Flutter can safely paint one scalar per
        // reported cell while the renderer integration is rolled out.
        let character_width = char_width(value, self.width_legacy, self.ambiguous_double_width);
        if character_width == 0 {
            self.append_to_previous_cell(value);
            return;
        }
        // Join Extended_Pictographic characters following a ZWJ (U+200D) into
        // the preceding emoji cluster (UAX #29: ExtPict Extend* ZWJ x ExtPict).
        if in_width_ranges(value as u32, generated_width_table::EXTENDED_PICTOGRAPHIC)
            && self.previous_cell_ends_with_zwj()
        {
            self.append_to_previous_cell(value);
            return;
        }
        let width = if character_width == 2 { 2 } else { 1 };
        // VT terminals defer wrapping until the *next printable character*.
        // Cursor motions after the final cell (for example CSI D) therefore
        // operate on the pending column instead of a line already scrolled.
        if self.cursor_col >= self.columns {
            if self.auto_wrap {
                let first = self.index(self.cursor_row, 0);
                self.cells[first].reserved[0] |= 1;
                self.mark_dirty(self.cursor_row);
                self.cursor_col = 0;
                self.line_feed();
            } else {
                // With DECAWM reset the cursor stays on the right margin and
                // each new glyph overwrites the last cell; it must not feed a
                // new line or scroll the screen.
                self.cursor_col = self.columns - 1;
            }
        }
        let mut width = width;
        if self.cursor_col + width > self.columns {
            if self.auto_wrap {
                // A wide glyph that does not fit also soft-wraps the row. Blank
                // the column it skips, then mark the row after erasing it.
                let last = self.index(self.cursor_row, self.columns - 1);
                self.cells[last] = TerminalCell::default();
                let first = self.index(self.cursor_row, 0);
                self.cells[first].reserved[0] |= 1;
                self.mark_dirty(self.cursor_row);
                self.cursor_col = 0;
                self.line_feed();
            } else {
                // A double-width glyph cannot straddle the right margin. Keep
                // it on the last column as a clipped single cell rather than
                // wrapping when autowrap is disabled.
                width = self.columns - self.cursor_col;
            }
        }
        let index = self.index(self.cursor_row, self.cursor_col);
        if self.insert_mode {
            let row_end = self.index(self.cursor_row, 0) + self.columns;
            let shift = min(width, row_end - index);
            if shift != 0 {
                self.cells
                    .copy_within(index..row_end - shift, index + shift);
            }
        }
        self.cells[index] = self.styled_cell(value as u32, width as u8);
        if width == 2 && self.cursor_col + 1 < self.columns {
            self.cells[index + 1] = self.styled_cell(0, 0);
        }
        self.mark_dirty(self.cursor_row);
        self.cursor_col += width;
        self.preceding_codepoint = value as u32;
    }

    fn intern_grapheme(&mut self, cluster: String) -> Option<u32> {
        if let Some(&id) = self.grapheme_ids.get(&cluster) {
            return Some(GRAPHEME_FLAG | id);
        }
        if self.graphemes.len() >= MAX_GRAPHEMES {
            return None;
        }
        let id = (self.graphemes.len() + 1) as u32;
        self.graphemes.push(cluster.clone());
        self.grapheme_ids.insert(cluster, id);
        Some(GRAPHEME_FLAG | id)
    }

    fn cell_base_scalar(&self, codepoint: u32) -> u32 {
        if codepoint & GRAPHEME_FLAG != 0 {
            let id = (codepoint & CODEPOINT_MASK) as usize;
            self.graphemes
                .get(id.wrapping_sub(1))
                .and_then(|s| s.chars().next())
                .map_or(0, |ch| ch as u32)
        } else {
            codepoint
        }
    }

    fn previous_cell_index(&self) -> Option<usize> {
        if self.cursor_col == 0 {
            return None;
        }
        let prev_col = self.cursor_col - 1;
        let prev = self.index(self.cursor_row, prev_col);
        if self.cells[prev].codepoint != 0 {
            return Some(prev);
        }
        if prev_col > 0 {
            let wide_base = self.index(self.cursor_row, prev_col - 1);
            if self.cells[wide_base].width == 2 && self.cells[wide_base].codepoint != 0 {
                return Some(wide_base);
            }
        }
        None
    }

    fn previous_cell_ends_with_zwj(&self) -> bool {
        let Some(index) = self.previous_cell_index() else {
            return false;
        };
        let cp = self.cells[index].codepoint;
        if cp & GRAPHEME_FLAG == 0 {
            return false;
        }
        let id = (cp & CODEPOINT_MASK) as usize;
        self.graphemes
            .get(id.wrapping_sub(1))
            .is_some_and(|s| s.ends_with('\u{200d}'))
    }

    fn append_to_previous_cell(&mut self, ch: char) {
        let Some(index) = self.previous_cell_index() else {
            return;
        };
        let cp = self.cells[index].codepoint;
        let mut cluster = if cp & GRAPHEME_FLAG != 0 {
            let id = (cp & CODEPOINT_MASK) as usize;
            let Some(existing) = self.graphemes.get(id.wrapping_sub(1)) else {
                return;
            };
            if existing.chars().count() >= MAX_GRAPHEME_CHARS {
                return;
            }
            existing.clone()
        } else {
            let Some(base) = char::from_u32(cp) else {
                return;
            };
            let mut s = String::with_capacity(base.len_utf8() + ch.len_utf8());
            s.push(base);
            s
        };
        cluster.push(ch);
        if let Some(encoded) = self.intern_grapheme(cluster) {
            self.cells[index].codepoint = encoded;
            self.mark_dirty(self.cursor_row);
        }
    }

    fn apply_variation_selector(&mut self, selector: char) {
        if self.width_legacy || self.cursor_col == 0 {
            return;
        }
        use generated_width_table::EXTENDED_PICTOGRAPHIC;
        if selector == '\u{fe0f}' {
            if self.cursor_col >= self.columns {
                return;
            }
            let base_col = self.cursor_col - 1;
            let base = self.index(self.cursor_row, base_col);
            let base_scalar = self.cell_base_scalar(self.cells[base].codepoint);
            if self.cells[base].width != 1 || !in_width_ranges(base_scalar, EXTENDED_PICTOGRAPHIC) {
                return;
            }
            self.cells[base].width = 2;
            let continuation = self.index(self.cursor_row, self.cursor_col);
            let mut continuation_cell = self.styled_cell(0, 0);
            continuation_cell.reserved[0] =
                (continuation_cell.reserved[0] & 1) | (self.cells[base].reserved[0] & !1);
            continuation_cell.reserved[2] = self.cells[base].reserved[2];
            self.cells[continuation] = continuation_cell;
            self.cursor_col += 1;
        } else {
            let base_col = if self.cursor_col >= 2 {
                let col = self.cursor_col - 2;
                let index = self.index(self.cursor_row, col);
                if self.cells[index].width == 2 {
                    Some(col)
                } else {
                    None
                }
            } else {
                None
            }
            .or_else(|| {
                if self.cursor_col == self.columns {
                    Some(self.cursor_col - 1)
                } else {
                    None
                }
            });
            let Some(base_col) = base_col else { return };
            let base = self.index(self.cursor_row, base_col);
            let base_scalar = self.cell_base_scalar(self.cells[base].codepoint);
            if self.cells[base].width != 2 || !in_width_ranges(base_scalar, EXTENDED_PICTOGRAPHIC) {
                return;
            }
            self.cells[base].width = 1;
            if base_col + 1 < self.columns {
                let continuation = self.index(self.cursor_row, base_col + 1);
                self.cells[continuation] = self.erase_cell();
            }
            self.cursor_col = base_col + 1;
        }
        self.mark_dirty(self.cursor_row);
    }

    fn translate_charset(&self, value: char) -> char {
        let dec_graphics = if self.use_g1_charset {
            self.g1_dec_graphics
        } else {
            self.g0_dec_graphics
        };
        if !dec_graphics {
            return value;
        }
        match value {
            '`' => '◆',
            'a' => '▒',
            'f' => '°',
            'g' => '±',
            'j' => '┘',
            'k' => '┐',
            'l' => '┌',
            'm' => '└',
            'n' => '┼',
            'o' => '⎺',
            'p' => '⎻',
            'q' => '─',
            'r' => '⎼',
            's' => '⎽',
            't' => '├',
            'u' => '┤',
            'v' => '┴',
            'w' => '┬',
            'x' => '│',
            'y' => '≤',
            'z' => '≥',
            '{' => 'π',
            '|' => '≠',
            '}' => '£',
            '~' => '·',
            _ => value,
        }
    }

    fn cell_hyperlink(cell: &TerminalCell) -> u16 {
        u16::from(cell.reserved[0] >> 1) | (u16::from((cell.reserved[2] >> 1) & 0x1f) << 7)
    }

    fn set_cell_hyperlink(cell: &mut TerminalCell, id: u16) {
        cell.reserved[0] = (cell.reserved[0] & 1) | ((id as u8 & 0x7f) << 1);
        cell.reserved[2] = (cell.reserved[2] & 0xc1) | ((((id >> 7) as u8) & 0x1f) << 1);
    }

    fn styled_cell(&self, codepoint: u32, width: u8) -> TerminalCell {
        let mut cell = TerminalCell {
            codepoint,
            foreground: self.cursor_style.foreground,
            background: self.cursor_style.background,
            attributes: self.cursor_style.attributes,
            underline_color: self.cursor_style.underline_color,
            width,
            reserved: [
                0,
                0,
                if self.protected_mode {
                    CELL_PROTECTED
                } else {
                    0
                },
            ],
        };
        Self::set_cell_hyperlink(&mut cell, self.active_hyperlink);
        cell
    }

    fn erase_cell(&self) -> TerminalCell {
        TerminalCell {
            codepoint: 0,
            foreground: self.cursor_style.foreground,
            background: self.cursor_style.background,
            attributes: 0,
            underline_color: 0,
            width: 0,
            reserved: [0; 3],
        }
    }

    fn erase_range(&mut self, start: usize, end: usize) {
        self.erase_range_with(start, end, false);
    }

    fn erase_range_selective(&mut self, start: usize, end: usize) {
        self.erase_range_with(start, end, true);
    }

    fn erase_range_with(&mut self, start: usize, end: usize, selective: bool) {
        let cell = self.erase_cell();
        for logical in start..end {
            let row = logical / self.columns;
            let column = logical % self.columns;
            let index = self.index(row, column);
            if selective && self.cells[index].reserved[2] & CELL_PROTECTED != 0 {
                continue;
            }
            self.cells[index] = cell;
            // A row whose end has been erased no longer runs into the next one.
            if column == self.columns - 1 {
                let first = self.index(row, 0);
                self.cells[first].reserved[0] &= !1;
            }
        }
        self.normalize_row(self.cursor_row);
    }

    fn normalize_row(&mut self, row: usize) {
        if row >= self.rows {
            return;
        }
        for column in 0..self.columns {
            let index = self.index(row, column);
            if self.cells[index].width == 0
                && (column == 0 || self.cells[self.index(row, column - 1)].width != 2)
            {
                self.cells[index] = self.erase_cell();
            } else if self.cells[index].width == 2
                && (column + 1 >= self.columns
                    || self.cells[self.index(row, column + 1)].width != 0)
            {
                self.cells[index].width = 1;
            }
        }
    }

    fn erase_chars(&mut self, count: usize) {
        let start = self.cursor_row * self.columns + self.cursor_col;
        let end = min(
            start.saturating_add(count),
            (self.cursor_row + 1) * self.columns,
        );
        self.erase_range(start, end);
        self.mark_dirty(self.cursor_row);
    }

    fn insert_blank_chars(&mut self, count: usize) {
        let row_start = self.index(self.cursor_row, 0);
        let start = row_start + self.cursor_col;
        let count = min(count, self.columns - self.cursor_col);
        if count == 0 {
            return;
        }
        self.cells
            .copy_within(start..row_start + self.columns - count, start + count);
        let cell = self.erase_cell();
        self.cells[start..start + count].fill(cell);
        self.normalize_row(self.cursor_row);
        self.mark_dirty(self.cursor_row);
    }

    fn delete_chars(&mut self, count: usize) {
        let row_start = self.index(self.cursor_row, 0);
        let start = row_start + self.cursor_col;
        let count = min(count, self.columns - self.cursor_col);
        if count == 0 {
            return;
        }
        self.cells
            .copy_within(start + count..row_start + self.columns, start);
        let cell = self.erase_cell();
        self.cells[row_start + self.columns - count..row_start + self.columns].fill(cell);
        self.normalize_row(self.cursor_row);
        self.mark_dirty(self.cursor_row);
    }

    fn insert_lines(&mut self, count: usize) {
        if self.cursor_row < self.margin_top || self.cursor_row > self.margin_bottom {
            return;
        }
        let count = min(count, self.margin_bottom - self.cursor_row + 1);
        for _ in 0..count {
            self.scroll_down_region(self.cursor_row, self.margin_bottom);
        }
    }

    fn delete_lines(&mut self, count: usize) {
        if self.cursor_row < self.margin_top || self.cursor_row > self.margin_bottom {
            return;
        }
        let count = min(count, self.margin_bottom - self.cursor_row + 1);
        for _ in 0..count {
            self.scroll_up_region(self.cursor_row, self.margin_bottom);
        }
    }

    /// Emits complete UTF-8 scalars while retaining an incomplete scalar at a
    /// PTY chunk boundary. Terminal streams are bytes, not strings: treating
    /// every chunk as a complete string corrupts CJK and emoji output.
    fn emit_utf8(&mut self, force_invalid: bool) {
        if self.utf8.is_empty() {
            return;
        }
        match std::str::from_utf8(&self.utf8) {
            Ok(text) => {
                let text = text.to_owned();
                self.utf8.clear();
                for value in text.chars() {
                    self.put_char(value);
                }
            }
            Err(error) if error.error_len().is_none() && !force_invalid => {}
            Err(error) => {
                // Keep any valid prefix, replace the malformed sequence, and
                // retry the remaining bytes. This matches replacement-decoder
                // behaviour without losing bytes after an invalid scalar.
                let valid = error.valid_up_to();
                let prefix = String::from_utf8_lossy(&self.utf8[..valid]).into_owned();
                let consumed = valid + error.error_len().unwrap_or(self.utf8.len() - valid);
                self.utf8.drain(..consumed);
                for value in prefix.chars() {
                    self.put_char(value);
                }
                self.put_char('\u{fffd}');
                self.emit_utf8(force_invalid);
            }
        }
    }

    /// Tracks UTF-8 sequence progress while OSC/DCS payload bytes are
    /// collected. The C1 terminator byte 0x9c (ST) must only terminate a
    /// string when it stands alone: as the middle or final byte of a CJK
    /// scalar (e.g. 菜 = E8 8F 9C, 机 = E6 9C BA) it is ordinary payload.
    /// Mirrors the Ground-state `self.utf8.is_empty()` guards for 8-bit C1
    /// introducers. The buffer only ever holds a valid incomplete prefix, so
    /// the trailing emit_utf8(false) in feed() retains it silently instead of
    /// printing replacement characters.
    fn track_string_utf8(&mut self, byte: u8) {
        if self.utf8.is_empty() {
            if matches!(byte, 0xc2..=0xf4) {
                self.utf8.push(byte);
            }
            return;
        }
        let expected = match self.utf8[0] {
            0xc2..=0xdf => 2,
            0xe0..=0xef => 3,
            _ => 4,
        };
        if matches!(byte, 0x80..=0xbf) && self.utf8.len() < expected {
            self.utf8.push(byte);
            if self.utf8.len() == expected {
                self.utf8.clear();
            }
        } else {
            self.utf8.clear();
            if matches!(byte, 0xc2..=0xf4) {
                self.utf8.push(byte);
            }
        }
    }

    fn control(&mut self, byte: u8) {
        self.emit_utf8(true);
        match byte {
            0x07 => self.bells += 1,
            0x08 => self.cursor_col = self.cursor_col.saturating_sub(1),
            0x09 => self.tab_forward(),
            0x0e => self.use_g1_charset = true,
            0x0f => self.use_g1_charset = false,
            b'\n' | 0x0b | 0x0c => {
                self.line_feed();
                if self.line_feed_mode {
                    self.cursor_col = 0;
                }
            }
            b'\r' => self.cursor_col = 0,
            _ => {}
        }
    }

    fn tab_forward(&mut self) {
        let start = min(self.cursor_col.saturating_add(1), self.columns - 1);
        if let Some(column) = (start..self.columns).find(|column| self.tab_stops[*column]) {
            self.cursor_col = column;
        } else if self.auto_wrap {
            self.cursor_col = self.columns;
        } else {
            self.cursor_col = self.columns - 1;
        }
    }

    fn resize_tab_stops(&mut self, columns: usize) {
        let old = std::mem::take(&mut self.tab_stops);
        self.tab_stops = vec![false; columns];
        let preserved = min(old.len(), columns);
        self.tab_stops[..preserved].copy_from_slice(&old[..preserved]);
        for column in (0..columns).step_by(8) {
            if column >= preserved {
                self.tab_stops[column] = true;
            }
        }
    }

    fn shift_row_left(&mut self, row: usize, amount: usize) {
        let start = self.index(row, 0);
        let amount = min(amount, self.columns);
        if amount == 0 {
            return;
        }
        self.cells
            .copy_within(start + amount..start + self.columns, start);
        let cell = self.erase_cell();
        self.cells[start + self.columns - amount..start + self.columns].fill(cell);
        self.cells[start].reserved[0] &= !1;
        self.normalize_row(row);
    }

    fn shift_row_right(&mut self, row: usize, amount: usize) {
        let start = self.index(row, 0);
        let amount = min(amount, self.columns);
        if amount == 0 {
            return;
        }
        self.cells
            .copy_within(start..start + self.columns - amount, start + amount);
        let cell = self.erase_cell();
        self.cells[start..start + amount].fill(cell);
        self.cells[start].reserved[0] &= !1;
        self.normalize_row(row);
    }

    fn shift_left(&mut self, amount: usize) {
        for row in self.margin_top..=self.margin_bottom {
            self.shift_row_left(row, amount);
        }
        self.dirty_start = min(self.dirty_start, self.margin_top);
        self.dirty_end = max(self.dirty_end, self.margin_bottom);
    }

    fn shift_right(&mut self, amount: usize) {
        for row in self.margin_top..=self.margin_bottom {
            self.shift_row_right(row, amount);
        }
        self.dirty_start = min(self.dirty_start, self.margin_top);
        self.dirty_end = max(self.dirty_end, self.margin_bottom);
    }

    fn back_index(&mut self) {
        if self.cursor_col == 0 {
            self.shift_right(1);
        } else {
            self.cursor_col -= 1;
        }
    }

    fn forward_index(&mut self) {
        if self.cursor_col + 1 >= self.columns {
            self.shift_left(1);
        } else {
            self.cursor_col += 1;
        }
    }

    fn parameter(&self, position: usize, fallback: usize) -> usize {
        self.params
            .get(position)
            .copied()
            .filter(|value| *value != 0)
            .map(usize::from)
            .unwrap_or(fallback)
    }

    fn csi(&mut self, final_byte: u8) {
        let amount = self.parameter(0, 1);
        let row_top = if self.origin_mode { self.margin_top } else { 0 };
        let row_bottom = if self.origin_mode {
            self.margin_bottom
        } else {
            self.rows - 1
        };
        match final_byte {
            b'A' if self.csi_intermediate == b' ' => self.shift_right(amount),
            b'A' => self.cursor_row = max(self.cursor_row.saturating_sub(amount), row_top),
            b'B' | b'e' => self.cursor_row = min(self.cursor_row + amount, row_bottom),
            b'C' => self.cursor_col = min(self.cursor_col + amount, self.columns - 1),
            b'a' => self.cursor_col = min(self.cursor_col + amount, self.columns - 1),
            b'D' => self.cursor_col = self.cursor_col.saturating_sub(amount),
            b'E' => {
                self.cursor_row = min(self.cursor_row + amount, row_bottom);
                self.cursor_col = 0;
            }
            b'F' => {
                self.cursor_row = max(self.cursor_row.saturating_sub(amount), row_top);
                self.cursor_col = 0;
            }
            b'G' | b'`' => {
                self.cursor_col = min(self.parameter(0, 1).saturating_sub(1), self.columns - 1);
            }
            b'H' | b'f' => {
                self.cursor_row = min(row_top + self.parameter(0, 1).saturating_sub(1), row_bottom);
                self.cursor_col = min(self.parameter(1, 1).saturating_sub(1), self.columns - 1);
            }
            b'd' => {
                self.cursor_row = min(row_top + self.parameter(0, 1).saturating_sub(1), row_bottom)
            }
            b'J' => {
                let selective = self.csi_prefix == b'?';
                let erase = |terminal: &mut Self, start: usize, end: usize| {
                    if selective {
                        terminal.erase_range_selective(start, end);
                    } else {
                        terminal.erase_range(start, end);
                    }
                };
                match self.params.first().copied().unwrap_or(0) {
                    0 => {
                        let start = self.cursor_row * self.columns + self.cursor_col;
                        erase(self, start, self.cells.len());
                        self.dirty_start = min(self.dirty_start, self.cursor_row);
                        self.dirty_end = self.rows - 1;
                    }
                    1 => {
                        let end = self.cursor_row * self.columns + self.cursor_col + 1;
                        erase(self, 0, end);
                        self.dirty_start = 0;
                        self.dirty_end = max(self.dirty_end, self.cursor_row);
                    }
                    2 => {
                        erase(self, 0, self.cells.len());
                        self.mark_all_dirty();
                    }
                    3 => {
                        self.scrollback_head = 0;
                        self.scrollback_len = 0;
                        self.history_epoch = self.history_epoch.wrapping_add(1);
                    }
                    _ => {}
                }
            }
            b'K' => {
                let selective = self.csi_prefix == b'?';
                let row_start = self.cursor_row * self.columns;
                let row_end = row_start + self.columns;
                let cursor = row_start + self.cursor_col;
                match self.params.first().copied().unwrap_or(0) {
                    0 => {
                        if selective {
                            self.erase_range_selective(cursor, row_end);
                        } else {
                            self.erase_range(cursor, row_end);
                        }
                    }
                    1 => {
                        if selective {
                            self.erase_range_selective(row_start, cursor + 1);
                        } else {
                            self.erase_range(row_start, cursor + 1);
                        }
                    }
                    2 => {
                        if selective {
                            self.erase_range_selective(row_start, row_end);
                        } else {
                            self.erase_range(row_start, row_end);
                        }
                    }
                    _ => {}
                }
                self.mark_dirty(self.cursor_row);
            }
            b'b' if self.csi_prefix == 0 => {
                if let Some(value) = char::from_u32(self.preceding_codepoint) {
                    for _ in 0..amount {
                        self.put_char(value);
                    }
                }
            }
            b'@' if self.csi_intermediate == 0 && self.csi_prefix == 0 => {
                self.insert_blank_chars(amount)
            }
            b'@' if self.csi_intermediate == b' ' => self.shift_left(amount),
            b'P' => self.delete_chars(amount),
            b'X' => self.erase_chars(amount),
            b'L' => self.insert_lines(amount),
            b'M' => self.delete_lines(amount),
            b'S' if self.csi_prefix == 0
                && self.csi_intermediate == 0
                && self.params.len() <= 1 =>
            {
                for _ in 0..amount {
                    self.scroll_up_region(self.margin_top, self.margin_bottom);
                }
            }
            b'T' if self.csi_prefix == 0
                && self.csi_intermediate == 0
                && self.params.len() <= 1 =>
            {
                for _ in 0..amount {
                    self.scroll_down_region(self.margin_top, self.margin_bottom);
                }
            }
            b'^' if self.csi_prefix == 0 && self.csi_intermediate == 0 => {
                // ECMA-48 SD; VT420 spells this T.
                for _ in 0..amount {
                    self.scroll_down_region(self.margin_top, self.margin_bottom);
                }
            }
            b'r' if self.csi_prefix == 0 => {
                let top = min(self.parameter(0, 1).saturating_sub(1), self.rows - 1);
                let bottom = min(
                    self.parameter(1, self.rows).saturating_sub(1),
                    self.rows - 1,
                );
                if top < bottom {
                    self.margin_top = top;
                    self.margin_bottom = bottom;
                } else {
                    // Invalid region: xterm falls back to the full screen.
                    self.margin_top = 0;
                    self.margin_bottom = self.rows - 1;
                }
                self.cursor_row = if self.origin_mode { self.margin_top } else { 0 };
                self.cursor_col = 0;
            }
            b'm' if self.csi_prefix == b'>' => {
                // XTMODKEYS: Pp = 4 selects modifyOtherKeys.
                if self.params.first().copied().unwrap_or(0) == 4 {
                    self.modify_other_keys = self.params.get(1).copied().unwrap_or(0).min(3) as u8;
                }
            }
            // SGR has no private prefix. ChatCode uses `CSI > 4 m` for
            // modifyOtherKeys; interpreting that as SGR 4 leaks underline
            // into every cell written afterwards.
            b'm' if self.csi_prefix == 0 => self.sgr(),
            b's' if self.csi_prefix == 0 => self.save_cursor(),
            b'u' if self.csi_prefix == b'>' => {
                // Kitty keyboard: push the current flags and enable new ones.
                if self.kitty_keyboard_stack.len() >= 32 {
                    self.kitty_keyboard_stack.remove(0);
                }
                self.kitty_keyboard_stack.push(self.kitty_keyboard_flags);
                self.kitty_keyboard_flags = self.params.first().copied().unwrap_or(0) as u32 & 0x1f;
            }
            b'u' if self.csi_prefix == b'<' => {
                // Kitty keyboard: pop the requested number of saved states.
                let count = self.parameter(0, 1);
                for _ in 0..count {
                    self.kitty_keyboard_flags = self.kitty_keyboard_stack.pop().unwrap_or(0);
                }
            }
            b'u' if self.csi_prefix == b'=' => {
                // Kitty keyboard: set/or/clear the flag bits.
                let flags = self.params.first().copied().unwrap_or(0) as u32 & 0x1f;
                match self.params.get(1).copied().unwrap_or(1) {
                    2 => self.kitty_keyboard_flags |= flags,
                    3 => self.kitty_keyboard_flags &= !flags,
                    _ => self.kitty_keyboard_flags = flags,
                }
            }
            b'u' if self.csi_prefix == 0 => self.restore_cursor(),
            b'I' => {
                for _ in 0..amount {
                    self.tab_forward();
                }
            }
            b'Z' => {
                for _ in 0..amount {
                    self.cursor_col = (0..self.cursor_col)
                        .rev()
                        .find(|column| self.tab_stops[*column])
                        .unwrap_or(0);
                }
            }
            b'g' if self.csi_prefix == 0 => match self.parameter(0, 0) {
                0 => self.tab_stops[self.cursor_col.min(self.columns - 1)] = false,
                3 => self.tab_stops.fill(false),
                _ => {}
            },
            b'W' if self.csi_prefix == b'?' && self.parameter(0, 0) == 5 => {
                // DECST8C: reset tab stops to columns 9, 17, 25, ...
                self.tab_stops.fill(false);
                for column in (0..self.columns).step_by(8) {
                    self.tab_stops[column] = true;
                }
            }
            b'h' | b'l' if self.csi_prefix == b'?' => {
                let enabled = final_byte == b'h';
                let modes = self.params.clone();
                for mode in modes {
                    self.set_dec_mode(mode, enabled);
                }
            }
            b'h' | b'l' if self.csi_prefix == 0 => {
                let enabled = final_byte == b'h';
                let modes = self.params.clone();
                for mode in modes {
                    match mode {
                        4 => self.insert_mode = enabled,
                        20 => self.line_feed_mode = enabled,
                        _ => {}
                    }
                }
            }
            b'p' if self.csi_intermediate == b'!' && self.csi_prefix == 0 => self.soft_reset(),
            b'p' if self.csi_intermediate == b'$' => {
                let mode = self.params.first().copied().unwrap_or(0);
                let (private, state) = if self.csi_prefix == b'?' {
                    (true, self.dec_mode_state(mode))
                } else if self.csi_prefix == 0 {
                    (
                        false,
                        match mode {
                            4 => Some(self.insert_mode),
                            20 => Some(self.line_feed_mode),
                            _ => None,
                        },
                    )
                } else {
                    (false, None)
                };
                let value = match state {
                    Some(true) => 1,
                    Some(false) => 2,
                    None => 0,
                };
                let marker = if private { "?" } else { "" };
                self.response
                    .extend_from_slice(format!("\x1b[{marker}{mode};{value}$y").as_bytes());
            }
            b'c' if self.csi_prefix == b'>' => {
                self.response.extend_from_slice(b"\x1b[>0;10;0c");
            }
            b'c' if self.csi_prefix == b'=' => {
                self.response.extend_from_slice(b"\x1bP!|00000000\x1b\\");
            }
            b'c' if self.csi_prefix == 0 && self.parameter(0, 0) == 0 => {
                // Keep this conservative and aligned with the Dart terminal.
                // Advertising graphics, printer, locator, or rectangular-edit
                // features that are not implemented makes applications select
                // output modes this terminal cannot render.
                self.response.extend_from_slice(b"\x1b[?1;2c");
            }
            b'n' if self.csi_prefix == 0 => match self.parameter(0, 0) {
                5 => self.response.extend_from_slice(b"\x1b[0n"),
                6 => self.response.extend_from_slice(
                    format!(
                        "\x1b[{};{}R",
                        self.cursor_row + 1,
                        min(self.cursor_col, self.columns - 1) + 1
                    )
                    .as_bytes(),
                ),
                _ => {}
            },
            b't' if self.csi_prefix == 0 => match self.parameter(0, 0) {
                18 | 19 => self.response.extend_from_slice(
                    format!("\x1b[8;{};{}t", self.rows, self.columns).as_bytes(),
                ),
                20 => {
                    self.response.extend_from_slice(b"\x1b]L");
                    self.response.extend_from_slice(self.title.as_bytes());
                    self.response.extend_from_slice(b"\x1b\\");
                }
                21 => {
                    self.response.extend_from_slice(b"\x1b]l");
                    self.response.extend_from_slice(self.title.as_bytes());
                    self.response.extend_from_slice(b"\x1b\\");
                }
                22 => {
                    if self.title_stack.len() >= 10 {
                        self.title_stack.remove(0);
                    }
                    self.title_stack.push(self.title.clone());
                }
                23 => {
                    if let Some(title) = self.title_stack.pop() {
                        self.title = title;
                        self.title_changed = true;
                    }
                }
                _ => {}
            },
            b'u' if self.csi_prefix == b'?' => {
                self.response
                    .extend_from_slice(format!("\x1b[?{}u", self.kitty_keyboard_flags).as_bytes());
            }
            b'q' if self.csi_prefix == b'>' => {
                self.response.extend_from_slice(b"\x1bP>|SSTerm\x1b\\");
            }
            b'q' if self.csi_intermediate == b'"' && self.csi_prefix == 0 => {
                // DECSCA: 1 protects subsequently written characters from
                // selective erase; 0 and 2 leave them erasable.
                self.protected_mode = self.params.first().copied().unwrap_or(0) == 1;
            }
            b'q' if self.csi_intermediate == b' ' => {
                self.cursor_shape = self.parameter(0, 0) as u32;
            }
            _ => {}
        }
    }

    fn sgr(&mut self) {
        if self.csi_raw.contains(&b':') {
            self.sgr_colon();
            return;
        }
        if self.params.is_empty() {
            self.cursor_style = CursorStyle::default();
            return;
        }
        let mut index = 0;
        while index < self.params.len() {
            let value = self.params[index] as u32;
            match value {
                0 => self.cursor_style = CursorStyle::default(),
                1 => self.cursor_style.attributes |= ATTR_BOLD,
                2 => self.cursor_style.attributes |= ATTR_FAINT,
                3 => self.cursor_style.attributes |= ATTR_ITALIC,
                4 => self.cursor_style.attributes |= ATTR_UNDERLINE,
                5 => self.cursor_style.attributes |= ATTR_BLINK,
                7 => self.cursor_style.attributes |= ATTR_INVERSE,
                8 => self.cursor_style.attributes |= ATTR_INVISIBLE,
                9 => self.cursor_style.attributes |= ATTR_STRIKETHROUGH,
                21 => self.cursor_style.attributes &= !ATTR_BOLD,
                22 => self.cursor_style.attributes &= !(ATTR_BOLD | ATTR_FAINT),
                23 => self.cursor_style.attributes &= !ATTR_ITALIC,
                24 => self.cursor_style.attributes &= !ATTR_UNDERLINE,
                25 => self.cursor_style.attributes &= !ATTR_BLINK,
                27 => self.cursor_style.attributes &= !ATTR_INVERSE,
                28 => self.cursor_style.attributes &= !ATTR_INVISIBLE,
                29 => self.cursor_style.attributes &= !ATTR_STRIKETHROUGH,
                30..=37 => self.cursor_style.foreground = COLOR_NAMED | (value - 30),
                39 => self.cursor_style.foreground = 0,
                40..=47 => self.cursor_style.background = COLOR_NAMED | (value - 40),
                49 => self.cursor_style.background = 0,
                53 => self.cursor_style.attributes |= ATTR_OVERLINE,
                55 => self.cursor_style.attributes &= !ATTR_OVERLINE,
                90..=97 => self.cursor_style.foreground = COLOR_NAMED | (value - 90 + 8),
                100..=107 => self.cursor_style.background = COLOR_NAMED | (value - 100 + 8),
                38 | 48 | 58 => {
                    let target = value;
                    if index + 2 < self.params.len() && self.params[index + 1] == 5 {
                        let color = COLOR_PALETTE | self.params[index + 2] as u32;
                        self.set_extended_color(target, color);
                        index += 2;
                    } else if index + 4 < self.params.len() && self.params[index + 1] == 2 {
                        let color = COLOR_RGB
                            | ((self.params[index + 2] as u32) << 16)
                            | ((self.params[index + 3] as u32) << 8)
                            | self.params[index + 4] as u32;
                        self.set_extended_color(target, color);
                        index += 4;
                    }
                }
                59 => self.cursor_style.underline_color = 0,
                _ => {}
            }
            index += 1;
        }
    }

    /// Parse ECMA-48 colon-separated SGR subparameters used by modern
    /// terminals for underline styles and truecolour.
    fn sgr_colon(&mut self) {
        let raw = String::from_utf8_lossy(&self.csi_raw).into_owned();
        for group in raw.split(';') {
            let parts: Vec<u32> = group
                .split(':')
                .map(|part| {
                    if part.is_empty() {
                        0
                    } else {
                        part.parse().unwrap_or(0)
                    }
                })
                .collect();
            if parts.is_empty() {
                self.cursor_style = CursorStyle::default();
                continue;
            }
            let value = parts[0];
            match value {
                0 => self.cursor_style = CursorStyle::default(),
                1 => self.cursor_style.attributes |= ATTR_BOLD,
                2 => self.cursor_style.attributes |= ATTR_FAINT,
                3 => self.cursor_style.attributes |= ATTR_ITALIC,
                4 => {
                    if parts.get(1).copied().unwrap_or(1) == 0 {
                        self.cursor_style.attributes &= !ATTR_UNDERLINE;
                    } else {
                        self.cursor_style.attributes |= ATTR_UNDERLINE;
                    }
                }
                5 => self.cursor_style.attributes |= ATTR_BLINK,
                7 => self.cursor_style.attributes |= ATTR_INVERSE,
                8 => self.cursor_style.attributes |= ATTR_INVISIBLE,
                9 => self.cursor_style.attributes |= ATTR_STRIKETHROUGH,
                21 => self.cursor_style.attributes &= !ATTR_BOLD,
                22 => self.cursor_style.attributes &= !(ATTR_BOLD | ATTR_FAINT),
                23 => self.cursor_style.attributes &= !ATTR_ITALIC,
                24 => self.cursor_style.attributes &= !ATTR_UNDERLINE,
                25 => self.cursor_style.attributes &= !ATTR_BLINK,
                27 => self.cursor_style.attributes &= !ATTR_INVERSE,
                28 => self.cursor_style.attributes &= !ATTR_INVISIBLE,
                29 => self.cursor_style.attributes &= !ATTR_STRIKETHROUGH,
                39 => self.cursor_style.foreground = 0,
                49 => self.cursor_style.background = 0,
                53 => self.cursor_style.attributes |= ATTR_OVERLINE,
                55 => self.cursor_style.attributes &= !ATTR_OVERLINE,
                59 => self.cursor_style.underline_color = 0,
                38 | 48 | 58 => {
                    let mode = parts.get(1).copied().unwrap_or(0);
                    if mode == 5 {
                        if let Some(index) = parts.get(2) {
                            self.set_extended_color(value, COLOR_PALETTE | (*index & 0xff));
                        }
                    } else if mode == 2 {
                        let offset = if parts.len() >= 6 && parts[2] == 0 {
                            3
                        } else {
                            2
                        };
                        if parts.len() >= offset + 3 {
                            let color = COLOR_RGB
                                | ((parts[offset] & 0xff) << 16)
                                | ((parts[offset + 1] & 0xff) << 8)
                                | (parts[offset + 2] & 0xff);
                            self.set_extended_color(value, color);
                        }
                    }
                }
                _ => {}
            }
        }
    }

    fn set_extended_color(&mut self, target: u32, color: u32) {
        match target {
            38 => self.cursor_style.foreground = color,
            48 => self.cursor_style.background = color,
            58 => self.cursor_style.underline_color = color,
            _ => {}
        }
    }

    fn mark_all_dirty(&mut self) {
        self.dirty_start = 0;
        self.dirty_end = self.rows - 1;
    }

    fn reset_saved_cursor(&mut self) {
        self.saved_cursor_col = 0;
        self.saved_cursor_row = 0;
        self.saved_cursor_style = CursorStyle::default();
        self.saved_g0_dec_graphics = false;
        self.saved_g1_dec_graphics = false;
        self.saved_use_g1_charset = false;
        self.saved_origin_mode = false;
        self.saved_protected_mode = false;
    }

    fn reset_alt_saved_cursor(&mut self) {
        self.alt_saved_cursor_col = 0;
        self.alt_saved_cursor_row = 0;
        self.alt_saved_cursor_style = CursorStyle::default();
        self.alt_saved_g0_dec_graphics = false;
        self.alt_saved_g1_dec_graphics = false;
        self.alt_saved_use_g1_charset = false;
        self.alt_saved_origin_mode = false;
        self.alt_saved_protected_mode = false;
    }

    fn save_cursor(&mut self) {
        self.saved_cursor_col = self.cursor_col;
        self.saved_cursor_row = self.cursor_row;
        self.saved_cursor_style = self.cursor_style;
        self.saved_g0_dec_graphics = self.g0_dec_graphics;
        self.saved_g1_dec_graphics = self.g1_dec_graphics;
        self.saved_use_g1_charset = self.use_g1_charset;
        self.saved_origin_mode = self.origin_mode;
        self.saved_protected_mode = self.protected_mode;
    }

    fn restore_cursor(&mut self) {
        self.cursor_col = min(self.saved_cursor_col, self.columns);
        self.cursor_row = min(self.saved_cursor_row, self.rows - 1);
        self.cursor_style = self.saved_cursor_style;
        self.g0_dec_graphics = self.saved_g0_dec_graphics;
        self.g1_dec_graphics = self.saved_g1_dec_graphics;
        self.use_g1_charset = self.saved_use_g1_charset;
        self.origin_mode = self.saved_origin_mode;
        self.protected_mode = self.saved_protected_mode;
    }

    fn soft_reset(&mut self) {
        self.margin_top = 0;
        self.margin_bottom = self.rows - 1;
        self.auto_wrap = true;
        self.insert_mode = false;
        self.line_feed_mode = false;
        self.origin_mode = false;
        self.cursor_visible_mode = true;
        self.cursor_blink_mode = false;
        self.cursor_keys_mode = false;
        self.reverse_display_mode = false;
        self.protected_mode = false;
        self.cursor_style = CursorStyle::default();
        self.g0_dec_graphics = false;
        self.g1_dec_graphics = false;
        self.use_g1_charset = false;
        self.cursor_col = 0;
        self.cursor_row = 0;
        self.mark_all_dirty();
    }

    fn hard_reset(&mut self) {
        self.cells.fill(TerminalCell::default());
        self.alt_cells.fill(TerminalCell::default());
        self.scrollback.fill(TerminalCell::default());
        self.scrollback_head = 0;
        self.scrollback_len = 0;
        self.tab_stops.fill(false);
        for column in (0..self.columns).step_by(8) {
            self.tab_stops[column] = true;
        }
        self.screen_head = 0;
        self.alt_screen_head = 0;
        self.using_alt = false;
        self.title_stack.clear();
        self.hyperlinks.clear();
        self.hyperlink_ids.clear();
        self.active_hyperlink = 0;
        self.hyperlink_epoch = self.hyperlink_epoch.wrapping_add(1);
        self.graphemes.clear();
        self.grapheme_ids.clear();
        self.grapheme_epoch = self.grapheme_epoch.wrapping_add(1);
        self.shell_marks.clear();
        self.shell_marks_epoch = self.shell_marks_epoch.wrapping_add(1);
        self.kitty_keyboard_flags = 0;
        self.kitty_keyboard_stack.clear();
        self.modify_other_keys = 0;
        self.alt_kitty_keyboard_flags = 0;
        self.alt_kitty_keyboard_stack.clear();
        self.alt_modify_other_keys = 0;
        self.mouse_mode = 0;
        self.mouse_report_mode = 0;
        self.mouse_pixel_mode = false;
        self.palette_overrides.fill(u32::MAX);
        self.foreground_override = u32::MAX;
        self.background_override = u32::MAX;
        self.cursor_override = u32::MAX;
        self.color_epoch = self.color_epoch.wrapping_add(1);
        self.reset_saved_cursor();
        self.reset_alt_saved_cursor();
        self.response.clear();
        self.clipboard.clear();
        self.notification.clear();
        self.osc.clear();
        self.dcs.clear();
        self.utf8.clear();
        self.state = ParseState::Ground;
        self.soft_reset();
        self.mark_all_dirty();
        self.history_epoch = self.history_epoch.wrapping_add(1);
    }

    fn use_alt_buffer(&mut self) {
        if self.using_alt {
            return;
        }
        std::mem::swap(&mut self.cells, &mut self.alt_cells);
        std::mem::swap(&mut self.screen_head, &mut self.alt_screen_head);
        std::mem::swap(&mut self.cursor_col, &mut self.alt_cursor_col);
        std::mem::swap(&mut self.cursor_row, &mut self.alt_cursor_row);
        std::mem::swap(&mut self.saved_cursor_col, &mut self.alt_saved_cursor_col);
        std::mem::swap(&mut self.saved_cursor_row, &mut self.alt_saved_cursor_row);
        std::mem::swap(
            &mut self.saved_cursor_style,
            &mut self.alt_saved_cursor_style,
        );
        std::mem::swap(
            &mut self.saved_g0_dec_graphics,
            &mut self.alt_saved_g0_dec_graphics,
        );
        std::mem::swap(
            &mut self.saved_g1_dec_graphics,
            &mut self.alt_saved_g1_dec_graphics,
        );
        std::mem::swap(
            &mut self.saved_use_g1_charset,
            &mut self.alt_saved_use_g1_charset,
        );
        std::mem::swap(&mut self.saved_origin_mode, &mut self.alt_saved_origin_mode);
        std::mem::swap(
            &mut self.saved_protected_mode,
            &mut self.alt_saved_protected_mode,
        );
        std::mem::swap(
            &mut self.kitty_keyboard_flags,
            &mut self.alt_kitty_keyboard_flags,
        );
        std::mem::swap(
            &mut self.kitty_keyboard_stack,
            &mut self.alt_kitty_keyboard_stack,
        );
        std::mem::swap(&mut self.modify_other_keys, &mut self.alt_modify_other_keys);
        self.using_alt = true;
        self.mark_all_dirty();
    }

    fn use_main_buffer(&mut self) {
        if !self.using_alt {
            return;
        }
        std::mem::swap(&mut self.cells, &mut self.alt_cells);
        std::mem::swap(&mut self.screen_head, &mut self.alt_screen_head);
        std::mem::swap(&mut self.cursor_col, &mut self.alt_cursor_col);
        std::mem::swap(&mut self.cursor_row, &mut self.alt_cursor_row);
        std::mem::swap(&mut self.saved_cursor_col, &mut self.alt_saved_cursor_col);
        std::mem::swap(&mut self.saved_cursor_row, &mut self.alt_saved_cursor_row);
        std::mem::swap(
            &mut self.saved_cursor_style,
            &mut self.alt_saved_cursor_style,
        );
        std::mem::swap(
            &mut self.saved_g0_dec_graphics,
            &mut self.alt_saved_g0_dec_graphics,
        );
        std::mem::swap(
            &mut self.saved_g1_dec_graphics,
            &mut self.alt_saved_g1_dec_graphics,
        );
        std::mem::swap(
            &mut self.saved_use_g1_charset,
            &mut self.alt_saved_use_g1_charset,
        );
        std::mem::swap(&mut self.saved_origin_mode, &mut self.alt_saved_origin_mode);
        std::mem::swap(
            &mut self.saved_protected_mode,
            &mut self.alt_saved_protected_mode,
        );
        std::mem::swap(
            &mut self.kitty_keyboard_flags,
            &mut self.alt_kitty_keyboard_flags,
        );
        std::mem::swap(
            &mut self.kitty_keyboard_stack,
            &mut self.alt_kitty_keyboard_stack,
        );
        std::mem::swap(&mut self.modify_other_keys, &mut self.alt_modify_other_keys);
        self.using_alt = false;
        self.mark_all_dirty();
    }

    fn clear_alt_buffer(&mut self) {
        if self.using_alt {
            self.cells.fill(TerminalCell::default());
            self.screen_head = 0;
            self.cursor_col = 0;
            self.cursor_row = 0;
            // Clearing a screen also discards the cursor saved on it, so a
            // later DECRC cannot jump back into the previous alt session.
            self.reset_saved_cursor();
            self.reset_active_keyboard_modes();
            // Re-entering an already active alternate screen clears cells
            // without a buffer switch to invalidate its render revisions.
            self.mark_all_dirty();
        } else {
            self.alt_cells.fill(TerminalCell::default());
            self.alt_screen_head = 0;
            self.alt_cursor_col = 0;
            self.alt_cursor_row = 0;
            self.reset_alt_saved_cursor();
            self.reset_alt_keyboard_modes();
        }
    }

    fn reset_alt_input_modes(&mut self) {
        // A full-screen application owns the keyboard while it runs. Reset
        // input modes a shell or previous program may have left enabled so
        // arrow and keypad keys are not sent in application form unexpectedly.
        self.cursor_keys_mode = false;
        self.app_keypad_mode = false;
    }

    fn reset_alt_keyboard_modes(&mut self) {
        self.alt_kitty_keyboard_flags = 0;
        self.alt_kitty_keyboard_stack.clear();
        self.alt_modify_other_keys = 0;
    }

    fn reset_active_keyboard_modes(&mut self) {
        self.kitty_keyboard_flags = 0;
        self.kitty_keyboard_stack.clear();
        self.modify_other_keys = 0;
    }

    fn set_dec_mode(&mut self, mode: u16, enabled: bool) {
        match mode {
            1 => self.cursor_keys_mode = enabled,
            5 => self.reverse_display_mode = enabled,
            6 => {
                self.origin_mode = enabled;
                self.cursor_col = 0;
                self.cursor_row = if enabled { self.margin_top } else { 0 };
            }
            7 => self.auto_wrap = enabled,
            9 => self.mouse_mode = if enabled { 1 } else { 0 },
            12 => self.cursor_blink_mode = enabled,
            25 => self.cursor_visible_mode = enabled,
            // VT200 button-event tracking reports both button presses and
            // releases.  Mode 1 is reserved for the older X10 (?9h)
            // press-only protocol; mapping ?1000h to it prevents ncurses
            // applications such as htop from recognizing a complete click.
            1000 => self.mouse_mode = if enabled { 2 } else { 0 },
            1002 => self.mouse_mode = if enabled { 3 } else { 0 },
            1003 => self.mouse_mode = if enabled { 4 } else { 0 },
            1004 => self.report_focus_mode = enabled,
            1005 => {
                self.mouse_report_mode = if enabled { 1 } else { 0 };
                if enabled {
                    self.mouse_pixel_mode = false;
                }
            }
            1006 => {
                self.mouse_report_mode = if enabled { 2 } else { 0 };
                if enabled {
                    self.mouse_pixel_mode = false;
                }
            }
            1007 => self.alt_buffer_mouse_scroll_mode = enabled,
            1015 => {
                self.mouse_report_mode = if enabled { 3 } else { 0 };
                if enabled {
                    self.mouse_pixel_mode = false;
                }
            }
            1016 => {
                self.mouse_pixel_mode = enabled;
                if enabled {
                    self.mouse_report_mode = 2;
                } else if self.mouse_report_mode == 2 {
                    self.mouse_report_mode = 0;
                }
            }
            2004 => self.bracketed_paste_mode = enabled,
            // DECSET 2026 (synchronized output) is surfaced in the snapshot
            // so the Flutter bridge can publish one complete frame at the
            // matching DECRST instead of repainting every partial update.
            2026 => self.synchronized_output_mode = enabled,
            47 => {
                if enabled {
                    self.save_cursor();
                    self.use_alt_buffer();
                    self.reset_alt_input_modes();
                    self.cursor_style = CursorStyle::default();
                } else {
                    self.use_main_buffer();
                    self.restore_cursor();
                }
            }
            1047 => {
                if enabled {
                    self.use_alt_buffer();
                    self.reset_alt_input_modes();
                    self.cursor_style = CursorStyle::default();
                } else {
                    self.clear_alt_buffer();
                    self.use_main_buffer();
                }
            }
            1048 => {
                if enabled {
                    self.save_cursor();
                } else {
                    self.restore_cursor();
                }
            }
            1049 => {
                if enabled {
                    self.save_cursor();
                    self.clear_alt_buffer();
                    self.use_alt_buffer();
                    self.reset_alt_input_modes();
                    self.cursor_style = CursorStyle::default();
                } else {
                    self.use_main_buffer();
                    self.restore_cursor();
                    self.cursor_style = CursorStyle::default();
                }
            }
            _ => {}
        }
    }

    fn dec_mode_state(&self, mode: u16) -> Option<bool> {
        Some(match mode {
            1 => self.cursor_keys_mode,
            5 => self.reverse_display_mode,
            6 => self.origin_mode,
            7 => self.auto_wrap,
            9 => self.mouse_mode == 1,
            12 => self.cursor_blink_mode,
            25 => self.cursor_visible_mode,
            47 | 1047 | 1049 => self.using_alt,
            1000 => self.mouse_mode == 2,
            1002 => self.mouse_mode == 3,
            1003 => self.mouse_mode == 4,
            1004 => self.report_focus_mode,
            1005 => self.mouse_report_mode == 1,
            1006 => self.mouse_report_mode == 2,
            1007 => self.alt_buffer_mouse_scroll_mode,
            1015 => self.mouse_report_mode == 3,
            1016 => self.mouse_pixel_mode,
            2004 => self.bracketed_paste_mode,
            2026 => self.synchronized_output_mode,
            _ => return None,
        })
    }

    fn sgr_string(&self) -> String {
        let mut parts = vec!["0".to_owned()];
        let attributes = self.cursor_style.attributes;
        for (bit, code) in [
            (ATTR_BOLD, "1"),
            (ATTR_FAINT, "2"),
            (ATTR_ITALIC, "3"),
            (ATTR_UNDERLINE, "4"),
            (ATTR_BLINK, "5"),
            (ATTR_INVERSE, "7"),
            (ATTR_INVISIBLE, "8"),
            (ATTR_STRIKETHROUGH, "9"),
            (ATTR_OVERLINE, "53"),
        ] {
            if attributes & bit != 0 {
                parts.push(code.to_owned());
            }
        }
        push_sgr_color(&mut parts, 30, self.cursor_style.foreground);
        push_sgr_color(&mut parts, 40, self.cursor_style.background);
        push_sgr_color(&mut parts, 58, self.cursor_style.underline_color);
        format!("{}m", parts.join(";"))
    }

    /// Sets the OSC 8 target for subsequently written cells. An empty URI
    /// closes the current link. URIs are interned so cells can store a small
    /// id instead of duplicated text.
    fn set_hyperlink(&mut self, uri: &str) {
        if uri.is_empty() {
            self.active_hyperlink = 0;
            return;
        }
        if uri.len() > 8192 {
            self.active_hyperlink = 0;
            return;
        }
        if let Some(id) = self.hyperlink_ids.get(uri) {
            self.active_hyperlink = *id;
            return;
        }
        if self.hyperlinks.len() >= MAX_HYPERLINKS {
            self.active_hyperlink = 0;
            return;
        }
        let id = (self.hyperlinks.len() + 1) as u16;
        self.hyperlinks.push(uri.to_owned());
        self.hyperlink_ids.insert(uri.to_owned(), id);
        self.active_hyperlink = id;
    }

    fn set_palette_override(&mut self, index: usize, rgb: u32) {
        if index < self.palette_overrides.len() {
            self.palette_overrides[index] = rgb & 0x00ff_ffff;
            self.color_epoch = self.color_epoch.wrapping_add(1);
        }
    }

    fn reset_palette_override(&mut self, index: usize) {
        if index < self.palette_overrides.len() {
            self.palette_overrides[index] = u32::MAX;
            self.color_epoch = self.color_epoch.wrapping_add(1);
        }
    }

    fn set_dynamic_color(&mut self, code: &str, rgb: Option<u32>) {
        let target = match code {
            "10" => &mut self.foreground_override,
            "11" => &mut self.background_override,
            "12" => &mut self.cursor_override,
            _ => return,
        };
        *target = rgb.unwrap_or(u32::MAX);
        self.color_epoch = self.color_epoch.wrapping_add(1);
    }

    fn active_foreground(&self) -> u32 {
        if self.foreground_override == u32::MAX {
            self.foreground_rgb
        } else {
            self.foreground_override
        }
    }

    fn active_background(&self) -> u32 {
        if self.background_override == u32::MAX {
            self.background_rgb
        } else {
            self.background_override
        }
    }

    fn active_cursor(&self) -> u32 {
        if self.cursor_override == u32::MAX {
            self.active_foreground()
        } else {
            self.cursor_override
        }
    }

    fn respond_osc_color(&mut self, code: &str, rgb: u32, terminator: u8) {
        let red = (rgb >> 16) & 0xff;
        let green = (rgb >> 8) & 0xff;
        let blue = rgb & 0xff;
        self.response.extend_from_slice(
            format!(
                "\x1b]{code};rgb:{0:02x}{0:02x}/{1:02x}{1:02x}/{2:02x}{2:02x}",
                red, green, blue
            )
            .as_bytes(),
        );
        if terminator == 0x07 {
            self.response.push(0x07);
        } else {
            self.response.extend_from_slice(b"\x1b\\");
        }
    }

    fn finish_osc(&mut self, terminator: u8) {
        let data = std::mem::take(&mut self.osc);
        // The parser stops collecting at the limit, so this may be incomplete.
        let truncated = data.len() >= MAX_STRING_BYTES;
        let Ok(text) = std::str::from_utf8(&data) else {
            return;
        };
        let (code, value) = match text.split_once(';') {
            Some((code, value)) => (code, value),
            None => (text, ""),
        };
        match code {
            "0" | "1" | "2" => {
                if let Ok(value) = CString::new(value) {
                    self.title = value;
                    self.title_changed = true;
                }
            }
            "7" => {
                if let Ok(value) = CString::new(value) {
                    self.working_directory = value;
                    self.cwd_changed = true;
                }
            }
            "10" | "11" | "12" => {
                if value == "?" {
                    let rgb = match code {
                        "10" => self.active_foreground(),
                        "11" => self.active_background(),
                        _ => self.active_cursor(),
                    };
                    self.respond_osc_color(code, rgb, terminator);
                } else if let Some(rgb) = parse_osc_color(value.split(';').next().unwrap_or("")) {
                    self.set_dynamic_color(code, Some(rgb));
                }
            }
            "110" | "111" | "112" => {
                let target = match code {
                    "110" => "10",
                    "111" => "11",
                    _ => "12",
                };
                self.set_dynamic_color(target, None);
            }
            "4" => {
                let mut rest = value;
                loop {
                    let Some((index_text, after)) = rest.split_once(';') else {
                        break;
                    };
                    let (spec, next) = match after.split_once(';') {
                        Some((spec, next)) => (spec, Some(next)),
                        None => (after, None),
                    };
                    if let Ok(index) = index_text.parse::<usize>() {
                        if spec == "?" {
                            if let Some(rgb) = self
                                .palette_overrides
                                .get(index)
                                .copied()
                                .filter(|rgb| *rgb != u32::MAX)
                            {
                                self.respond_osc_color(&format!("4;{index}"), rgb, terminator);
                            }
                        } else if let Some(rgb) = parse_osc_color(spec) {
                            self.set_palette_override(index, rgb);
                        }
                    }
                    match next {
                        Some(next) if !next.is_empty() => rest = next,
                        _ => break,
                    }
                }
            }
            "104" => {
                if value.is_empty() {
                    self.palette_overrides.fill(u32::MAX);
                } else {
                    for index in value
                        .split(';')
                        .filter_map(|part| part.parse::<usize>().ok())
                    {
                        if let Some(slot) = self.palette_overrides.get_mut(index) {
                            *slot = u32::MAX;
                        }
                    }
                }
                self.color_epoch = self.color_epoch.wrapping_add(1);
            }
            "52" if !truncated => self.request_clipboard_write(value),
            "9" if !truncated => {
                // OSC 9;4;... is ConEmu/Windows Terminal progress reporting, not a notification.
                if value != "4" && !value.starts_with("4;") {
                    self.queue_notification("", value);
                }
            }
            "777" if !truncated => {
                if let Some(rest) = value.strip_prefix("notify;") {
                    let (title, body) = match rest.split_once(';') {
                        Some((title, body)) => (title, body),
                        None => ("", rest),
                    };
                    self.queue_notification(title, body);
                }
            }
            "99" if !truncated => {
                if let Some((meta, payload)) = value.split_once(';') {
                    let is_incomplete = meta.split(':').any(|part| part == "d=0");
                    let is_query = meta.split(':').any(|part| part == "p=?");
                    let is_close = meta.split(':').any(|part| part == "p=close");
                    if !is_incomplete && !is_query && !is_close {
                        self.queue_notification("", payload);
                    }
                }
            }
            "8" if !truncated => {
                if let Some((_params, uri)) = value.split_once(';') {
                    self.set_hyperlink(uri);
                }
            }
            "133" if !truncated => self.handle_shell_integration(value, false),
            "633" if !truncated => self.handle_shell_integration(value, true),
            "1337" if value == "Capabilities" => {
                self.response
                    .extend_from_slice(b"\x1b]1337;Capabilities=T3MSc6Ts2B");
                if terminator == 0x07 {
                    self.response.push(0x07);
                } else {
                    self.response.extend_from_slice(b"\x1b\\");
                }
            }
            _ => {}
        }
    }

    fn current_absolute_row(&self) -> u64 {
        self.scrollback_sequence + self.cursor_row as u64
    }

    fn handle_shell_integration(&mut self, value: &str, is_vscode_633: bool) {
        let mut parts = value.split(';');
        let Some(kind) = parts.next() else {
            return;
        };
        if is_vscode_633 && kind == "P" {
            for prop in parts {
                if let Some(cwd) = prop.strip_prefix("Cwd=") {
                    if !cwd.is_empty() {
                        if let Ok(value) = CString::new(cwd) {
                            self.working_directory = value;
                            self.cwd_changed = true;
                        }
                    }
                }
            }
            return;
        }
        // Command marks apply to the main screen transcript.
        if self.using_alt {
            return;
        }
        let abs_row = self.current_absolute_row();
        match kind {
            "A" => {
                if self.shell_marks.len() >= MAX_SHELL_MARKS {
                    self.shell_marks.remove(0);
                }
                self.shell_marks.push(StoredShellMark {
                    prompt_abs: Some(abs_row),
                    command_abs: None,
                    output_abs: None,
                    end_abs: None,
                    exit_code: None,
                });
                self.shell_marks_epoch = self.shell_marks_epoch.wrapping_add(1);
            }
            "B" => {
                if let Some(last) = self.shell_marks.last_mut() {
                    last.command_abs = Some(abs_row);
                    self.shell_marks_epoch = self.shell_marks_epoch.wrapping_add(1);
                }
            }
            "C" => {
                if let Some(last) = self.shell_marks.last_mut() {
                    last.output_abs = Some(abs_row);
                    self.shell_marks_epoch = self.shell_marks_epoch.wrapping_add(1);
                }
            }
            "D" => {
                let exit_code = parts.next().and_then(|s| s.parse::<i32>().ok());
                if let Some(last) = self.shell_marks.last_mut() {
                    last.end_abs = Some(abs_row);
                    if exit_code.is_some() {
                        last.exit_code = exit_code;
                    }
                    self.shell_marks_epoch = self.shell_marks_epoch.wrapping_add(1);
                }
            }
            _ => {}
        }
    }

    fn export_shell_marks(&self) -> Vec<ShellCommandMark> {
        let base = self
            .scrollback_sequence
            .saturating_sub(self.scrollback_len as u64);
        let to_rel = |abs: Option<u64>| -> i64 {
            match abs {
                Some(row) if row >= base => (row - base) as i64,
                _ => -1,
            }
        };
        self.shell_marks
            .iter()
            .filter_map(|mark| {
                let prompt_row = to_rel(mark.prompt_abs);
                let command_row = to_rel(mark.command_abs);
                let output_row = to_rel(mark.output_abs);
                let end_row = to_rel(mark.end_abs);
                if prompt_row < 0 && command_row < 0 && output_row < 0 && end_row < 0 {
                    return None;
                }
                Some(ShellCommandMark {
                    prompt_row,
                    command_row,
                    output_row,
                    end_row,
                    exit_code: mark.exit_code.unwrap_or(0),
                    has_exit_code: u32::from(mark.exit_code.is_some()),
                })
            })
            .collect()
    }

    /// Queues a desktop notification payload encoded as `title\0body` (UTF-8),
    /// stripping NULs/control characters and capping total length to 1024 bytes.
    fn queue_notification(&mut self, title: &str, body: &str) {
        fn clean(input: &str, max_bytes: usize) -> String {
            let mut out = String::new();
            for ch in input.trim().chars() {
                if ch == '\0' || (ch.is_control() && ch != ' ') {
                    continue;
                }
                if out.len() + ch.len_utf8() > max_bytes {
                    break;
                }
                out.push(ch);
            }
            out
        }
        let title = clean(title, 256);
        let body = clean(body, 768);
        if title.is_empty() && body.is_empty() {
            return;
        }
        let mut encoded = Vec::with_capacity(title.len() + 1 + body.len());
        encoded.extend_from_slice(title.as_bytes());
        encoded.push(0);
        encoded.extend_from_slice(body.as_bytes());
        self.notification = encoded;
    }

    /// Handles `OSC 52 ; targets ; base64`. Only writes to the clipboard are
    /// honoured: answering the `?` query would hand the host's clipboard to
    /// whatever program is running, possibly on a remote machine.
    fn request_clipboard_write(&mut self, value: &str) {
        let Some((targets, data)) = value.split_once(';') else {
            return;
        };
        // No targets means the clipboard; `p` alone is the X11 primary
        // selection, which should not replace the clipboard.
        let wants_clipboard = targets.is_empty() || targets.contains(['c', 's']);
        if wants_clipboard && !data.is_empty() && data != "?" {
            self.clipboard = data.as_bytes().to_vec();
        }
    }

    fn finish_dcs(&mut self) {
        let data = std::mem::take(&mut self.dcs);

        // DECRQSS: DCS $ q Pt ST. Reply with DCS 1 $ r <status string> ST
        // for the queries whose state this core actually owns.
        if let Some(query) = data.strip_prefix(b"$q") {
            let reply = match query {
                b"m" => Some(self.sgr_string()),
                b"\"q" => Some(format!("{}\"q", u8::from(self.protected_mode))),
                b" q" => Some(format!("{} q", self.cursor_shape)),
                b"r" => Some(format!(
                    "{};{}r",
                    self.margin_top + 1,
                    self.margin_bottom + 1
                )),
                _ => None,
            };
            match reply {
                Some(reply) => {
                    self.response.extend_from_slice(b"\x1bP1$r");
                    self.response.extend_from_slice(reply.as_bytes());
                    self.response.extend_from_slice(b"\x1b\\");
                }
                None => self.response.extend_from_slice(b"\x1bP0$r\x1b\\"),
            }
            return;
        }

        let Some(query) = data.strip_prefix(b"+q") else {
            return;
        };
        let Ok(names) = std::str::from_utf8(query) else {
            self.response.extend_from_slice(b"\x1bP0+r\x1b\\");
            return;
        };
        let mut pairs = Vec::new();
        for name in names.split(';') {
            if name.is_empty() {
                continue;
            }
            // XTGETTCAP names are hex-encoded termcap/terminfo capabilities.
            let value = match name.to_ascii_lowercase().as_str() {
                "696e646e" => Some("\x1b[%p1%dS"), // indn
                "544e" => Some("xterm-256color"),  // TN
                "436f" => Some("256"),             // Co
                "636f6c6f7273" => Some("256"),     // colors
                "524742" => Some("8/8/8"),         // RGB
                _ => None,
            };
            if let Some(value) = value {
                pairs.push(format!("{name}={}", hex_encode(value.as_bytes())));
            }
        }
        if pairs.is_empty() {
            self.response.extend_from_slice(b"\x1bP0+r\x1b\\");
        } else {
            self.response
                .extend_from_slice(format!("\x1bP1+r{}\x1b\\", pairs.join(";")).as_bytes());
        }
    }

    /// Drops the prefix of a plain line flood that cannot possibly remain in
    /// either the visible screen or bounded scrollback.
    ///
    /// This is deliberately strict. Any escape sequence, non-ASCII byte,
    /// unusual control character, wrapped line, alternate screen, or custom
    /// scrolling region falls back to the byte-for-byte parser below.
    fn fast_forward_plain_line_flood(&mut self, input: &[u8]) -> usize {
        if self.using_alt
            || self.state != ParseState::Ground
            || !self.utf8.is_empty()
            || self.margin_top != 0
            || self.margin_bottom != self.rows - 1
            || self.insert_mode
            || self.use_g1_charset
            || self.g0_dec_graphics
            || self.protected_mode
            || self.active_hyperlink != 0
        {
            return 0;
        }

        let retained_line_feeds = self
            .max_scrollback_rows
            .saturating_add(self.rows)
            .saturating_sub(1);
        if retained_line_feeds == 0 {
            return 0;
        }

        let mut line_feeds = 0usize;
        let mut column = self.cursor_col;
        let mut index = 0usize;
        while index < input.len() {
            match input[index] {
                0x20..=0x7e => {
                    if column >= self.columns {
                        return 0;
                    }
                    column += 1;
                    index += 1;
                }
                b'\r' if input.get(index + 1) == Some(&b'\n') => {
                    line_feeds += 1;
                    column = 0;
                    index += 2;
                }
                _ => return 0,
            }
        }

        if line_feeds <= retained_line_feeds {
            return 0;
        }

        let skipped_line_feeds = line_feeds - retained_line_feeds;
        let mut seen = 0usize;
        let mut suffix_start = 0usize;
        for (index, &byte) in input.iter().enumerate() {
            if byte == b'\n' {
                seen += 1;
                if seen == skipped_line_feeds {
                    suffix_start = index + 1;
                    break;
                }
            }
        }

        let total_scrolls = self
            .cursor_row
            .saturating_add(line_feeds)
            .saturating_sub(self.rows - 1);
        self.scrollback_sequence = self.scrollback_sequence.wrapping_add(total_scrolls as u64);

        self.cells.fill(TerminalCell::default());
        self.screen_head = 0;
        self.scrollback_head = 0;
        self.scrollback_len = self.max_scrollback_rows;
        self.scrollback[..self.scrollback_len * self.columns].fill(TerminalCell::default());

        let mut logical_row = 0usize;
        let mut line_start = suffix_start;
        for line_end in suffix_start..input.len() {
            if input[line_end] != b'\n' {
                continue;
            }
            let content_end = line_end - 1; // Input was validated as CRLF.
            let row = if logical_row < self.scrollback_len {
                &mut self.scrollback[logical_row * self.columns..(logical_row + 1) * self.columns]
            } else {
                let screen_row = logical_row - self.scrollback_len;
                &mut self.cells[screen_row * self.columns..(screen_row + 1) * self.columns]
            };
            for (column, &byte) in input[line_start..content_end].iter().enumerate() {
                row[column] = TerminalCell {
                    codepoint: u32::from(byte),
                    foreground: self.cursor_style.foreground,
                    background: self.cursor_style.background,
                    attributes: self.cursor_style.attributes,
                    underline_color: self.cursor_style.underline_color,
                    width: 1,
                    reserved: [0; 3],
                };
            }
            logical_row += 1;
            line_start = line_end + 1;
        }

        let final_row = &mut self.cells[(self.rows - 1) * self.columns..self.rows * self.columns];
        for (column, &byte) in input[line_start..].iter().enumerate() {
            final_row[column] = TerminalCell {
                codepoint: u32::from(byte),
                foreground: self.cursor_style.foreground,
                background: self.cursor_style.background,
                attributes: self.cursor_style.attributes,
                underline_color: self.cursor_style.underline_color,
                width: 1,
                reserved: [0; 3],
            };
        }
        self.cursor_col = input.len() - line_start;
        self.cursor_row = self.rows - 1;
        self.history_epoch = self.history_epoch.wrapping_add(1);
        self.mark_all_dirty();
        input.len()
    }

    pub fn feed(&mut self, input: &[u8]) -> TerminalUpdate {
        self.reset_update();
        if !input.is_empty() {
            self.generation = self.generation.wrapping_add(1);
        }
        let input = &input[self.fast_forward_plain_line_flood(input)..];
        for &byte in input {
            match self.state {
                ParseState::Ground => match byte {
                    0x84 if self.utf8.is_empty() => self.line_feed(),
                    0x85 if self.utf8.is_empty() => {
                        self.line_feed();
                        self.cursor_col = 0;
                    }
                    0x88 if self.utf8.is_empty() => {
                        if self.cursor_col < self.columns {
                            self.tab_stops[self.cursor_col] = true;
                        }
                    }
                    0x8d if self.utf8.is_empty() => self.reverse_index(),
                    0x8e | 0x8f if self.utf8.is_empty() => {}
                    0x9a if self.utf8.is_empty() => {
                        self.response.extend_from_slice(b"\x1b[?1;2c");
                    }
                    0x9c if self.utf8.is_empty() => {}
                    0x9b if self.utf8.is_empty() => {
                        self.params.clear();
                        self.params.push(0);
                        self.csi_raw.clear();
                        self.csi_prefix = 0;
                        self.csi_intermediate = 0;
                        self.state = ParseState::Csi;
                    }
                    0x9d if self.utf8.is_empty() => {
                        self.osc.clear();
                        self.state = ParseState::Osc;
                    }
                    0x90 if self.utf8.is_empty() => {
                        self.dcs.clear();
                        self.state = ParseState::Dcs;
                    }
                    // C1 SOS (0x98), PM (0x9e), and APC (0x9f) strings are
                    // not display text. Consume them through ST just as the
                    // 7-bit ESC-prefixed forms below.
                    0x98 | 0x9e | 0x9f if self.utf8.is_empty() => {
                        self.state = ParseState::IgnoreString;
                    }
                    0x1b => {
                        self.emit_utf8(true);
                        self.state = ParseState::Escape;
                    }
                    0x00..=0x1f | 0x7f => self.control(byte),
                    0x20..=0x7e if self.utf8.is_empty() => self.put_char(char::from(byte)),
                    _ => {
                        self.utf8.push(byte);
                        self.emit_utf8(false);
                    }
                },
                ParseState::Escape => match byte {
                    b'[' => {
                        self.params.clear();
                        self.params.push(0);
                        self.csi_raw.clear();
                        self.csi_prefix = 0;
                        self.csi_intermediate = 0;
                        self.state = ParseState::Csi;
                    }
                    b']' => {
                        self.osc.clear();
                        self.state = ParseState::Osc;
                    }
                    b'P' => {
                        self.dcs.clear();
                        self.state = ParseState::Dcs;
                    }
                    // APC contains the Kitty graphics protocol (`ESC _ G`).
                    // PM and SOS are likewise non-rendering string controls.
                    b'_' | b'^' | b'X' => self.state = ParseState::IgnoreString,
                    b'(' => self.state = ParseState::CharsetG0,
                    b')' => self.state = ParseState::CharsetG1,
                    b'#' => self.state = ParseState::EscapeHash,
                    b'*' | b'+' | b'-' | b'.' | b'/' | b'%' => {
                        self.state = ParseState::EscapeIgnore
                    }
                    b'Z' => {
                        self.response.extend_from_slice(b"\x1b[?1;2c");
                        self.state = ParseState::Ground;
                    }
                    b'7' => {
                        self.save_cursor();
                        self.state = ParseState::Ground;
                    }
                    b'8' => {
                        self.restore_cursor();
                        self.state = ParseState::Ground;
                    }
                    b'D' => {
                        self.line_feed();
                        self.state = ParseState::Ground;
                    }
                    b'E' => {
                        self.line_feed();
                        self.cursor_col = 0;
                        self.state = ParseState::Ground;
                    }
                    b'6' => {
                        self.back_index();
                        self.state = ParseState::Ground;
                    }
                    b'9' => {
                        self.forward_index();
                        self.state = ParseState::Ground;
                    }
                    b'M' => {
                        self.reverse_index();
                        self.state = ParseState::Ground;
                    }
                    b'H' => {
                        if self.cursor_col < self.columns {
                            self.tab_stops[self.cursor_col] = true;
                        }
                        self.state = ParseState::Ground;
                    }
                    b'c' => {
                        self.hard_reset();
                        self.state = ParseState::Ground;
                    }
                    b'=' => {
                        self.app_keypad_mode = true;
                        self.state = ParseState::Ground;
                    }
                    b'>' => {
                        self.app_keypad_mode = false;
                        self.state = ParseState::Ground;
                    }
                    _ => self.state = ParseState::Ground,
                },
                ParseState::Csi => match byte {
                    0x18 | 0x1a => self.state = ParseState::Ground,
                    0x1b => self.state = ParseState::Escape,
                    // ECMA-48 private parameter marker bytes. Retaining all
                    // four matters beyond SGR too: ChatCode follows `CSI > 4 m`
                    // with `CSI < u`, which must not become ordinary CSI u
                    // (restore cursor) after the '<' is discarded.
                    0x3c..=0x3f if self.params.len() == 1 && self.params[0] == 0 => {
                        self.csi_prefix = byte
                    }
                    b'0'..=b'9' => {
                        self.csi_raw.push(byte);
                        let last = self.params.len() - 1;
                        self.params[last] = self.params[last]
                            .saturating_mul(10)
                            .saturating_add(u16::from(byte - b'0'));
                    }
                    b';' => {
                        if self.csi_raw.len() < MAX_CSI_BYTES {
                            self.csi_raw.push(byte);
                        }
                        if self.params.len() < MAX_CSI_PARAMS {
                            self.params.push(0);
                        }
                    }
                    b':' => {
                        if self.csi_raw.len() < MAX_CSI_BYTES {
                            self.csi_raw.push(byte);
                        }
                    }
                    0x20..=0x2f => self.csi_intermediate = byte,
                    0x40..=0x7e => {
                        self.csi(byte);
                        self.state = ParseState::Ground;
                    }
                    _ => {}
                },
                ParseState::Osc => match byte {
                    0x9c if self.utf8.is_empty() => {
                        self.finish_osc(b'\\');
                        self.state = ParseState::Ground;
                    }
                    0x18 | 0x1a => {
                        self.osc.clear();
                        self.utf8.clear();
                        self.state = ParseState::Ground;
                    }
                    0x07 => {
                        self.finish_osc(0x07);
                        self.utf8.clear();
                        self.state = ParseState::Ground;
                    }
                    0x1b => {
                        self.utf8.clear();
                        self.state = ParseState::OscEscape;
                    }
                    _ => {
                        self.track_string_utf8(byte);
                        if self.osc.len() < MAX_STRING_BYTES {
                            self.osc.push(byte);
                        }
                    }
                },
                ParseState::OscEscape => {
                    if byte == b'\\' {
                        self.finish_osc(b'\\');
                        self.utf8.clear();
                        self.state = ParseState::Ground;
                    } else {
                        if self.osc.len() < MAX_STRING_BYTES {
                            self.osc.push(0x1b);
                        }
                        if self.osc.len() < MAX_STRING_BYTES {
                            self.osc.push(byte);
                        }
                        self.track_string_utf8(byte);
                        self.state = ParseState::Osc;
                    }
                }
                ParseState::Dcs => match byte {
                    0x9c if self.utf8.is_empty() => {
                        self.finish_dcs();
                        self.utf8.clear();
                        self.state = ParseState::Ground;
                    }
                    0x18 | 0x1a => {
                        self.dcs.clear();
                        self.utf8.clear();
                        self.state = ParseState::Ground;
                    }
                    0x1b => {
                        self.utf8.clear();
                        self.state = ParseState::DcsEscape;
                    }
                    _ => {
                        self.track_string_utf8(byte);
                        if self.dcs.len() < MAX_STRING_BYTES {
                            self.dcs.push(byte);
                        }
                    }
                },
                ParseState::DcsEscape => {
                    if byte == b'\\' {
                        self.finish_dcs();
                        self.utf8.clear();
                        self.state = ParseState::Ground;
                    } else {
                        if self.dcs.len() < MAX_STRING_BYTES {
                            self.dcs.push(0x1b);
                        }
                        if self.dcs.len() < MAX_STRING_BYTES {
                            self.dcs.push(byte);
                        }
                        self.track_string_utf8(byte);
                        self.state = ParseState::Dcs;
                    }
                }
                ParseState::IgnoreString => match byte {
                    0x9c => self.state = ParseState::Ground,
                    0x18 | 0x1a => self.state = ParseState::Ground,
                    0x1b => self.state = ParseState::IgnoreStringEscape,
                    _ => {}
                },
                ParseState::IgnoreStringEscape => {
                    // String Terminator is ESC \\. Any other byte belongs to
                    // the ignored payload, including a literal ESC byte.
                    self.state = if byte == b'\\' {
                        ParseState::Ground
                    } else {
                        ParseState::IgnoreString
                    };
                }
                ParseState::CharsetG0 => {
                    self.g0_dec_graphics = byte == b'0';
                    self.state = ParseState::Ground;
                }
                ParseState::CharsetG1 => {
                    self.g1_dec_graphics = byte == b'0';
                    self.state = ParseState::Ground;
                }
                ParseState::EscapeHash => {
                    if byte == b'8' {
                        self.align_screen();
                    }
                    self.state = ParseState::Ground;
                }
                ParseState::EscapeIgnore => self.state = ParseState::Ground,
            }
        }
        self.emit_utf8(false);
        self.commit_render_damage();
        TerminalUpdate {
            dirty_row_start: if self.dirty_start == self.rows {
                u32::MAX
            } else {
                self.dirty_start as u32
            },
            dirty_row_end: self.dirty_end as u32,
            cursor_col: self.cursor_col as u32,
            cursor_row: self.cursor_row as u32,
            bell_count: self.bells,
            title_changed: self.title_changed as u32,
            working_directory_changed: self.cwd_changed as u32,
        }
    }

    pub fn resize(&mut self, columns: usize, rows: usize) {
        // 处于备用屏（如 vim）时，主屏内容和光标暂存在 `alt_cells` / `alt_cursor_*`
        // 里（两块屏幕通过交换切换）。先切回主屏，按主屏的规则重排并保留历史，
        // 再切回备用屏；否则主屏会被当成备用屏直接截断，退出后无论怎么调整宽度
        // 都无法恢复。
        if self.using_alt {
            let main_cursor = (self.alt_cursor_col, self.alt_cursor_row);
            // `?1049h` 在进入备用屏时保存的光标就是主屏光标；重排会移动它，退出时
            // `?1049l` 恢复的位置也要跟着移动，否则光标会落在错误的行上。备用屏
            // 激活时主屏的保存槽位于 `alt_saved_cursor_*`。
            let saved_is_main_cursor =
                (self.alt_saved_cursor_col, self.alt_saved_cursor_row) == main_cursor;
            self.use_main_buffer();
            self.resize_screen(columns, rows);
            if saved_is_main_cursor {
                self.saved_cursor_col = self.cursor_col;
                self.saved_cursor_row = self.cursor_row;
            }
            self.use_alt_buffer();
            return;
        }
        self.resize_screen(columns, rows);
    }

    fn resize_screen(&mut self, columns: usize, rows: usize) {
        let columns = max(columns, 1);
        let rows = max(rows, 1);
        if columns != self.columns {
            self.resize_main_with_reflow(columns, rows);
            return;
        }
        let old_columns = self.columns;
        let old_rows = self.rows;
        let old_cells = self.cells.clone();
        let old_scrollback = std::mem::take(&mut self.scrollback);
        let old_scrollback_head = self.scrollback_head;
        let old_scrollback_len = self.scrollback_len;
        let mut cells = vec![TerminalCell::default(); columns * rows];
        let mut alt_cells = vec![TerminalCell::default(); columns * rows];
        let copy_columns = min(old_columns, columns);

        // Resizing the main screen changes the boundary between viewport and
        // scrollback. Mirror xterm's height semantics: first move the cursor
        // into the new viewport, then discard only rows below it. Moving every
        // top row into history regardless of cursor position creates visible
        // blank lines whenever a bottom-docked panel opens.
        let shrinking_main = !self.using_alt && rows < old_rows;
        let removed_main_rows = if shrinking_main {
            min(old_rows - rows, self.cursor_row.saturating_sub(rows - 1))
        } else {
            0
        };
        let popped_main_rows = if shrinking_main {
            old_rows - rows - removed_main_rows
        } else {
            0
        };
        let restored_history_rows = if !self.using_alt && rows > old_rows {
            min(rows - old_rows, old_scrollback_len)
        } else {
            0
        };
        let main_source_row_start = removed_main_rows;
        let main_destination_row_start = restored_history_rows;
        // In the alternate screen no main-history rows are removed/restored,
        // but the active grid still has to fit the shorter destination.
        let main_current_rows = min(
            old_rows - main_source_row_start - popped_main_rows,
            rows - main_destination_row_start,
        );

        // The alternate screen has no scrollback, but uses the same cursor
        // rule so height-only changes do not insert artificial blank rows.
        let alt_source_row_start = if rows < old_rows {
            min(
                old_rows - rows,
                self.alt_cursor_row.saturating_sub(rows - 1),
            )
        } else {
            0
        };
        let alt_copied_rows = min(rows, old_rows - alt_source_row_start);

        for row in 0..restored_history_rows {
            let old_row = (old_scrollback_head + old_scrollback_len - restored_history_rows + row)
                % self.max_scrollback_rows;
            let old_offset = old_row * old_columns;
            let destination_offset = row * columns;
            cells[destination_offset..destination_offset + copy_columns]
                .copy_from_slice(&old_scrollback[old_offset..old_offset + copy_columns]);
        }
        for row in 0..main_current_rows {
            let source_row = main_source_row_start + row;
            let destination_row = main_destination_row_start + row;
            for col in 0..copy_columns {
                cells[destination_row * columns + col] = self.cells[self.index(source_row, col)];
            }
        }
        for row in 0..alt_copied_rows {
            let source_row = alt_source_row_start + row;
            let destination_row = row;
            for col in 0..min(columns, self.columns) {
                let alt_index =
                    ((self.alt_screen_head + source_row) % old_rows) * self.columns + col;
                alt_cells[destination_row * columns + col] = self.alt_cells[alt_index];
            }
        }
        self.resize_tab_stops(columns);
        self.columns = columns;
        self.rows = rows;
        self.margin_top = 0;
        self.margin_bottom = rows - 1;
        self.cells = cells;
        self.alt_cells = alt_cells;
        self.screen_head = 0;
        self.alt_screen_head = 0;
        self.cursor_col = min(self.cursor_col, columns - 1);
        self.cursor_row = min(
            self.cursor_row.saturating_sub(main_source_row_start) + main_destination_row_start,
            rows - 1,
        );
        self.alt_cursor_col = min(self.alt_cursor_col, columns - 1);
        self.alt_cursor_row = min(
            self.alt_cursor_row.saturating_sub(alt_source_row_start),
            rows - 1,
        );
        self.scrollback =
            vec![TerminalCell::default(); columns.saturating_mul(self.max_scrollback_rows)];
        self.scrollback_head = 0;
        let history_source_len = if shrinking_main {
            old_scrollback_len + removed_main_rows
        } else {
            old_scrollback_len - restored_history_rows
        };
        self.scrollback_len = min(history_source_len, self.max_scrollback_rows);
        if self.max_scrollback_rows != 0 {
            let retained_start = history_source_len - self.scrollback_len;
            for row in 0..self.scrollback_len {
                let source_row = retained_start + row;
                let destination_offset = row * columns;
                if source_row < old_scrollback_len {
                    let old_row = (old_scrollback_head + source_row) % self.max_scrollback_rows;
                    let old_offset = old_row * old_columns;
                    self.scrollback[destination_offset..destination_offset + copy_columns]
                        .copy_from_slice(&old_scrollback[old_offset..old_offset + copy_columns]);
                } else {
                    let screen_row = source_row - old_scrollback_len;
                    let source_offset = ((self.screen_head + screen_row) % old_rows) * old_columns;
                    self.scrollback[destination_offset..destination_offset + copy_columns]
                        .copy_from_slice(&old_cells[source_offset..source_offset + copy_columns]);
                }
            }
        }
        self.history_epoch = self.history_epoch.wrapping_add(1);
        self.mark_all_dirty();
        self.generation = self.generation.wrapping_add(1);
        self.commit_render_damage();
    }

    /// Reflow the main screen and its history when the viewport width changes.
    ///
    /// The Flutter mirror deliberately disables its own reflow for SSH because
    /// Rust owns the authoritative screen. Copying only `min(old, new)` cells
    /// here would therefore permanently drop the right side of every line
    /// during a side-by-side split. Reflowing the complete transcript keeps
    /// those cells as wrapped rows instead.
    fn resize_main_with_reflow(&mut self, columns: usize, rows: usize) {
        let old_columns = self.columns;
        let old_rows = self.rows;
        let old_scrollback_len = self.scrollback_len;
        let old_scrollback_head = self.scrollback_head;
        let cursor_source_row = old_scrollback_len + self.cursor_row;
        let cursor_source_col = min(self.cursor_col, old_columns - 1);
        let mut cursor_row = 0;
        let mut cursor_col = 0;
        let mut reflowed = Vec::<Vec<TerminalCell>>::new();
        let mut screen_source_rows = self.cursor_row + 1;
        for row in 0..old_rows {
            let start = self.index(row, 0);
            if self.cells[start..start + old_columns]
                .iter()
                .any(|cell| *cell != TerminalCell::default())
            {
                screen_source_rows = max(screen_source_rows, row + 1);
            }
        }
        let source_row_count = old_scrollback_len + screen_source_rows;
        let mut logical = Vec::<TerminalCell>::new();
        let mut logical_cursor_offset = None;

        for source_row in 0..source_row_count {
            let source = if source_row < old_scrollback_len {
                let history_row = (old_scrollback_head + source_row) % self.max_scrollback_rows;
                &self.scrollback[history_row * old_columns..(history_row + 1) * old_columns]
            } else {
                let screen_row = source_row - old_scrollback_len;
                let start = self.index(screen_row, 0);
                &self.cells[start..start + old_columns]
            };

            let mut length = source
                .iter()
                .rposition(|cell| {
                    let mut cell = *cell;
                    cell.reserved[1] = 0;
                    cell != TerminalCell::default()
                })
                .map_or(0, |index| index + 1);
            if source_row == cursor_source_row {
                length = max(length, cursor_source_col + 1);
                logical_cursor_offset = Some(logical.len() + cursor_source_col);
            }

            logical.extend_from_slice(&source[..length]);

            // A full row is normally an auto-wrap continuation. Coalescing it
            // with the following row lets a later width increase reconstruct
            // text that was wrapped for a temporary side-by-side split.
            let soft_wrapped = source.first().is_some_and(|cell| cell.reserved[0] & 1 != 0);
            if !soft_wrapped || source_row + 1 == source_row_count {
                let output_start = reflowed.len();
                let mut row = Vec::<TerminalCell>::with_capacity(columns);
                let mut index = 0usize;
                let mut cursor_position: Option<(usize, usize)> = None;
                while index < logical.len() {
                    let mut cell = logical[index];
                    let mut advance = 1usize;
                    if cell.width == 2 {
                        // Keep a double-width glyph and its placeholder on the
                        // same reflowed row; splitting them leaves a stray
                        // half-cell at the right edge and an orphan at the left
                        // edge of the next row.
                        if index + 1 < logical.len() && logical[index + 1].width == 0 {
                            advance = 2;
                        } else {
                            cell.width = 1;
                        }
                    } else if cell.width == 0 {
                        // A continuation cell without its leading half is not
                        // renderable on its own; keep it as a blank cell.
                        cell.codepoint = 0;
                        cell.width = 1;
                    }
                    let mut cell_width = if cell.width == 2 { 2 } else { 1 };
                    if cell_width > columns {
                        cell.width = 1;
                        cell_width = 1;
                        advance = 1;
                    }
                    if row.len() + cell_width > columns {
                        row.resize(columns, TerminalCell::default());
                        for cell in &mut row {
                            cell.reserved[0] &= !1;
                            cell.reserved[1] = 0;
                        }
                        reflowed.push(row);
                        row = Vec::with_capacity(columns);
                    }
                    let column = row.len();
                    if let Some(offset) = logical_cursor_offset {
                        if offset == index {
                            cursor_position = Some((reflowed.len(), column));
                        } else if advance == 2 && offset == index + 1 {
                            cursor_position = Some((reflowed.len(), column + 1));
                        }
                    }
                    row.push(cell);
                    if advance == 2 {
                        row.push(logical[index + 1]);
                    }
                    index += advance;
                    if row.len() == columns {
                        for cell in &mut row {
                            cell.reserved[0] &= !1;
                            cell.reserved[1] = 0;
                        }
                        reflowed.push(row);
                        row = Vec::with_capacity(columns);
                    }
                }
                if !row.is_empty() {
                    row.resize(columns, TerminalCell::default());
                    for cell in &mut row {
                        cell.reserved[0] &= !1;
                        cell.reserved[1] = 0;
                    }
                    reflowed.push(row);
                } else if reflowed.len() == output_start {
                    // An empty logical line still occupies a screen row.
                    reflowed.push(vec![TerminalCell::default(); columns]);
                }
                // Every row but the last in this run is a soft-wrap
                // continuation. Clear stale markers on the final row.
                let run_end = reflowed.len() - 1;
                for target in &mut reflowed[output_start..run_end] {
                    target[0].reserved[0] |= 1;
                }
                if let Some((row, column)) = cursor_position {
                    cursor_row = row;
                    cursor_col = column;
                }
                logical_cursor_offset = None;
                logical.clear();
            }
        }

        let screen_start = reflowed.len().saturating_sub(rows);
        let history_len = min(screen_start, self.max_scrollback_rows);
        let history_start = screen_start - history_len;
        let mut cells = vec![TerminalCell::default(); columns * rows];
        for row in 0..min(rows, reflowed.len() - screen_start) {
            cells[row * columns..(row + 1) * columns]
                .copy_from_slice(&reflowed[screen_start + row]);
        }
        let mut scrollback =
            vec![TerminalCell::default(); columns.saturating_mul(self.max_scrollback_rows)];
        for row in 0..history_len {
            scrollback[row * columns..(row + 1) * columns]
                .copy_from_slice(&reflowed[history_start + row]);
        }

        // The alternate buffer has no history. Its applications generally
        // redraw after SIGWINCH, so retain the newest visible rows while the
        // resize is in flight rather than attempting to manufacture wrapping.
        let alt_copied_rows = min(rows, old_rows);
        let alt_source_start = old_rows - alt_copied_rows;
        let mut alt_cells = vec![TerminalCell::default(); columns * rows];
        let copy_columns = min(old_columns, columns);
        for row in 0..alt_copied_rows {
            let source_row = alt_source_start + row;
            let source_offset = ((self.alt_screen_head + source_row) % old_rows) * old_columns;
            let destination_offset = row * columns;
            alt_cells[destination_offset..destination_offset + copy_columns]
                .copy_from_slice(&self.alt_cells[source_offset..source_offset + copy_columns]);
        }

        self.resize_tab_stops(columns);
        self.columns = columns;
        self.rows = rows;
        self.margin_top = 0;
        self.margin_bottom = rows - 1;
        self.cells = cells;
        self.alt_cells = alt_cells;
        self.screen_head = 0;
        self.alt_screen_head = 0;
        self.cursor_col = cursor_col;
        self.cursor_row = min(cursor_row.saturating_sub(screen_start), rows - 1);
        self.alt_cursor_col = min(self.alt_cursor_col, columns - 1);
        self.alt_cursor_row = min(
            self.alt_cursor_row.saturating_sub(alt_source_start),
            rows - 1,
        );
        self.scrollback = scrollback;
        self.scrollback_head = 0;
        self.scrollback_len = history_len;
        self.history_epoch = self.history_epoch.wrapping_add(1);
        self.mark_all_dirty();
        self.generation = self.generation.wrapping_add(1);
        self.commit_render_damage();
    }

    fn snapshot_metadata(&self) -> TerminalSnapshot {
        let mode_flags = (self.insert_mode as u32) * MODE_INSERT
            | (self.line_feed_mode as u32) * MODE_LINE_FEED
            | (self.cursor_keys_mode as u32) * MODE_CURSOR_KEYS
            | (self.reverse_display_mode as u32) * MODE_REVERSE_DISPLAY
            | (self.origin_mode as u32) * MODE_ORIGIN
            | (self.auto_wrap as u32) * MODE_AUTO_WRAP
            | (self.cursor_blink_mode as u32) * MODE_CURSOR_BLINK
            | (self.cursor_visible_mode as u32) * MODE_CURSOR_VISIBLE
            | (self.app_keypad_mode as u32) * MODE_APP_KEYPAD
            | (self.report_focus_mode as u32) * MODE_REPORT_FOCUS
            | (self.alt_buffer_mouse_scroll_mode as u32) * MODE_ALT_MOUSE_SCROLL
            | (self.bracketed_paste_mode as u32) * MODE_BRACKETED_PASTE
            | (self.synchronized_output_mode as u32) * MODE_SYNCHRONIZED_OUTPUT;
        TerminalSnapshot {
            columns: self.columns as u32,
            rows: self.rows as u32,
            scrollback_rows: self.scrollback_len as u32,
            cursor_col: min(self.cursor_col, self.columns.saturating_sub(1)) as u32,
            cursor_row: self.cursor_row as u32,
            using_alternate_screen: self.using_alt as u32,
            mode_flags,
            mouse_mode: self.mouse_mode,
            mouse_report_mode: self.mouse_report_mode,
            cursor_shape: self.cursor_shape,
            generation: self.generation,
            scrollback_sequence: self.scrollback_sequence,
            history_epoch: self.history_epoch,
        }
    }

    fn row_text(&self, row: usize) -> String {
        if row >= self.rows {
            return String::new();
        }
        let begin = self.index(row, 0);
        // Same rule as the Dart buffer: a blank cell is a space, except for
        // the placeholder that follows a wide character.
        let mut text = String::with_capacity(self.columns);
        let mut previous_width = 0;
        for cell in &self.cells[begin..begin + self.columns] {
            match cell.codepoint {
                0 if previous_width == 2 => {}
                0 => text.push(' '),
                value if value & GRAPHEME_FLAG != 0 => {
                    let id = (value & CODEPOINT_MASK) as usize;
                    if let Some(cluster) = self.graphemes.get(id.wrapping_sub(1)) {
                        text.push_str(cluster);
                    }
                }
                value => text.extend(char::from_u32(value)),
            }
            previous_width = cell.width;
        }
        text.trim_end().to_owned()
    }
}

fn parse_osc_color(value: &str) -> Option<u32> {
    fn component(value: &str) -> Option<u32> {
        if value.is_empty() || value.len() > 4 {
            return None;
        }
        let parsed = u32::from_str_radix(value, 16).ok()?;
        let max = (1u32 << (value.len() * 4)) - 1;
        Some((parsed * 255 + max / 2) / max)
    }

    let value = value.trim();
    if let Some(rgb) = value.strip_prefix("rgb:") {
        let parts: Vec<&str> = rgb.split('/').collect();
        if parts.len() != 3 {
            return None;
        }
        return Some(
            (component(parts[0])? << 16) | (component(parts[1])? << 8) | component(parts[2])?,
        );
    }
    if let Some(hex) = value.strip_prefix('#') {
        if hex.len() == 3 || hex.len() == 6 || hex.len() == 12 {
            let stride = hex.len() / 3;
            let parse = |offset: usize| -> Option<u32> {
                if stride == 4 {
                    component(&hex[offset..offset + 4])
                } else if stride == 2 {
                    u8::from_str_radix(&hex[offset..offset + 2], 16)
                        .ok()
                        .map(u32::from)
                } else {
                    let digit = u8::from_str_radix(&hex[offset..offset + 1], 16).ok()?;
                    Some(u32::from(digit) * 17)
                }
            };
            return Some((parse(0)? << 16) | (parse(stride)? << 8) | parse(stride * 2)?);
        }
    }
    None
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut output = String::with_capacity(bytes.len() * 2);
    for &byte in bytes {
        output.push(HEX[(byte >> 4) as usize] as char);
        output.push(HEX[(byte & 0xf) as usize] as char);
    }
    output
}

fn push_sgr_color(parts: &mut Vec<String>, selector: u32, color: u32) {
    if color == 0 {
        return;
    }
    let value = color & 0x1ff_ffff;
    match color & 0xfe00_0000 {
        COLOR_NAMED => {
            if selector == 58 {
                parts.push(format!("58;5;{value}"));
            } else if value < 8 {
                parts.push((selector + value).to_string());
            } else {
                parts.push((selector + 60 + value - 8).to_string());
            }
        }
        COLOR_PALETTE => {
            let base = if selector == 30 { 38 } else { selector };
            parts.push(format!("{base};5;{value}"));
        }
        COLOR_RGB => {
            let base = if selector == 30 { 38 } else { selector };
            let red = (value >> 16) & 0xff;
            let green = (value >> 8) & 0xff;
            let blue = value & 0xff;
            parts.push(format!("{base};2;{red};{green};{blue}"));
        }
        _ => {}
    }
}

fn in_width_ranges(codepoint: u32, ranges: &[(u32, u32)]) -> bool {
    ranges
        .binary_search_by(|&(start, end)| {
            if codepoint < start {
                std::cmp::Ordering::Greater
            } else if codepoint > end {
                std::cmp::Ordering::Less
            } else {
                std::cmp::Ordering::Equal
            }
        })
        .is_ok()
}

fn char_width(value: char, legacy: bool, ambiguous_double_width: bool) -> usize {
    use generated_width_table as widths;
    let codepoint = value as u32;
    if codepoint < 0x7f {
        return usize::from(codepoint >= 0x20);
    }
    let (zero, wide) = if legacy {
        (widths::LEGACY_ZERO, widths::LEGACY_WIDE)
    } else {
        (widths::MODERN_ZERO, widths::MODERN_WIDE)
    };
    if in_width_ranges(codepoint, zero) {
        return 0;
    }
    if in_width_ranges(codepoint, wide) {
        return 2;
    }
    if !legacy && ambiguous_double_width && in_width_ranges(codepoint, widths::AMBIGUOUS) {
        return 2;
    }
    1
}

/// Width query for verifying that the native parser and Dart width policy
/// agree on every Unicode scalar. Invalid scalar values return `u32::MAX`.
#[no_mangle]
pub extern "C" fn ssterm_terminal_codepoint_width(
    codepoint: u32,
    profile: u32,
    ambiguous_double_width: u32,
) -> u32 {
    char::from_u32(codepoint).map_or(u32::MAX, |value| {
        char_width(value, profile == 1, ambiguous_double_width != 0) as u32
    })
}

fn pack_xterm_cells(cells: &[TerminalCell], output: &mut [u32]) {
    const WORDS_PER_CELL: usize = 5;
    const WIDTH_SHIFT: u32 = 22;
    const WRAP_SHIFT: u32 = 24;
    const FIXED_ROWS_SHIFT: u32 = 25;
    for (index, cell) in cells.iter().enumerate() {
        let offset = index * WORDS_PER_CELL;
        output[offset] = cell.foreground;
        output[offset + 1] = cell.background;
        // The row-continues-on-next-row marker lives on a row's first cell.
        // History rows also carry their count of fixed rows there. Dart strips
        // both again when importing (see Terminal.applyPackedHistory).
        output[offset + 2] = (cell.attributes & !HYPERLINK_MASK)
            | (u32::from(TerminalCore::cell_hyperlink(cell)) << HYPERLINK_SHIFT)
            | (u32::from(cell.reserved[0] & 1) << WRAP_SHIFT)
            | (u32::from(cell.reserved[1]) << FIXED_ROWS_SHIFT);
        output[offset + 3] = cell.codepoint | (u32::from(cell.width) << WIDTH_SHIFT);
        output[offset + 4] = cell.underline_color;
    }
}

#[no_mangle]
pub extern "C" fn ssterm_terminal_create(columns: u32, rows: u32) -> *mut TerminalCore {
    Box::into_raw(Box::new(TerminalCore::new(columns as usize, rows as usize)))
}
#[no_mangle]
pub extern "C" fn ssterm_terminal_create_with_scrollback(
    columns: u32,
    rows: u32,
    max_scrollback_rows: u32,
) -> *mut TerminalCore {
    Box::into_raw(Box::new(TerminalCore::with_scrollback(
        columns as usize,
        rows as usize,
        max_scrollback_rows as usize,
    )))
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or a unique pointer returned by one of this
/// library's terminal creation functions. It must not be used afterwards.
pub unsafe extern "C" fn ssterm_terminal_destroy(terminal: *mut TerminalCore) {
    if !terminal.is_null() {
        drop(Box::from_raw(terminal));
    }
}

#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
/// Profile 0 is modern; profile 1 is legacy. Existing cells keep their width.
pub unsafe extern "C" fn ssterm_terminal_set_width_policy(
    terminal: *mut TerminalCore,
    profile: u32,
    ambiguous_double_width: u32,
) {
    if let Some(terminal) = terminal.as_mut() {
        terminal.width_legacy = profile == 1;
        terminal.ambiguous_double_width = ambiguous_double_width != 0;
    }
}
#[no_mangle]
/// # Safety
///
/// `terminal` must point to a live terminal from this library. `bytes` must
/// be null only when `length` is zero; otherwise it must reference `length`
/// readable bytes for this call's duration.
pub unsafe extern "C" fn ssterm_terminal_feed(
    terminal: *mut TerminalCore,
    bytes: *const u8,
    length: usize,
) -> TerminalUpdate {
    if terminal.is_null() || (bytes.is_null() && length != 0) {
        return TerminalUpdate::default();
    }
    let input = if length == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(bytes, length)
    };
    (*terminal).feed(input)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal created by this
/// library, with no concurrent access to that terminal.
pub unsafe extern "C" fn ssterm_terminal_resize(
    terminal: *mut TerminalCore,
    columns: u32,
    rows: u32,
) {
    if let Some(terminal) = terminal.as_mut() {
        terminal.resize(columns as usize, rows as usize);
    }
}
#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_set_background_rgb(terminal: *mut TerminalCore, rgb: u32) {
    if let Some(terminal) = terminal.as_mut() {
        terminal.background_rgb = rgb & 0x00ff_ffff;
    }
}

#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_set_foreground_rgb(terminal: *mut TerminalCore, rgb: u32) {
    if let Some(terminal) = terminal.as_mut() {
        terminal.foreground_rgb = rgb & 0x00ff_ffff;
    }
}

#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_take_response(
    terminal: *mut TerminalCore,
    destination: *mut u8,
    destination_capacity: usize,
) -> usize {
    let Some(terminal) = terminal.as_mut() else {
        return 0;
    };
    let required = terminal.response.len();
    if required == 0 || destination.is_null() || destination_capacity < required {
        return required;
    }
    std::ptr::copy_nonoverlapping(terminal.response.as_ptr(), destination, required);
    terminal.response.clear();
    required
}
/// # Safety
///
/// `terminal` must be null or a live terminal from this library. When non-null,
/// `destination` must reference writable `destination_capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_take_clipboard(
    terminal: *mut TerminalCore,
    destination: *mut u8,
    destination_capacity: usize,
) -> usize {
    let Some(terminal) = terminal.as_mut() else {
        return 0;
    };
    let required = terminal.clipboard.len();
    if required == 0 || destination.is_null() || destination_capacity < required {
        return required;
    }
    std::ptr::copy_nonoverlapping(terminal.clipboard.as_ptr(), destination, required);
    terminal.clipboard = Vec::new();
    required
}

/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
/// `destination` must reference writable `destination_capacity` bytes.
/// Returns a UTF-8 `title\0body` payload for OSC 9 / 777 / 99 notifications.
#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_take_notification(
    terminal: *mut TerminalCore,
    destination: *mut u8,
    destination_capacity: usize,
) -> usize {
    let Some(terminal) = terminal.as_mut() else {
        return 0;
    };
    let required = terminal.notification.len();
    if required == 0 || destination.is_null() || destination_capacity < required {
        return required;
    }
    std::ptr::copy_nonoverlapping(terminal.notification.as_ptr(), destination, required);
    terminal.notification = Vec::new();
    required
}

#[no_mangle]
/// # Safety
///
/// `terminal` must be null or a live terminal from this library. When non-null,
/// `destination` must reference writable `destination_length` bytes.
pub unsafe extern "C" fn ssterm_terminal_row_text(
    terminal: *const TerminalCore,
    row: u32,
    destination: *mut c_char,
    destination_length: usize,
) -> usize {
    let Some(terminal) = terminal.as_ref() else {
        return 0;
    };
    let text = terminal.row_text(row as usize);
    let needed = text.len();
    if !destination.is_null() && destination_length > needed {
        std::ptr::copy_nonoverlapping(text.as_ptr().cast(), destination, needed);
        *destination.add(needed) = 0;
    }
    needed
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal created by this
/// library and must not be concurrently mutated.
pub unsafe extern "C" fn ssterm_terminal_cell(
    terminal: *const TerminalCore,
    row: u32,
    column: u32,
) -> TerminalCell {
    let Some(terminal) = terminal.as_ref() else {
        return TerminalCell::default();
    };
    if row as usize >= terminal.rows || column as usize >= terminal.columns {
        return TerminalCell::default();
    }
    terminal.cells[terminal.index(row as usize, column as usize)]
}

#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_snapshot(
    terminal: *const TerminalCore,
    metadata: *mut TerminalSnapshot,
    destination: *mut TerminalCell,
    destination_capacity: usize,
) -> usize {
    let Some(terminal) = terminal.as_ref() else {
        return 0;
    };
    if let Some(metadata) = metadata.as_mut() {
        *metadata = terminal.snapshot_metadata();
    }

    let required = terminal.cells.len();
    if destination.is_null() || destination_capacity < required {
        return required;
    }
    for row in 0..terminal.rows {
        let source = terminal.index(row, 0);
        std::ptr::copy_nonoverlapping(
            terminal.cells[source..source + terminal.columns].as_ptr(),
            destination.add(row * terminal.columns),
            terminal.columns,
        );
    }
    required
}

#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_snapshot_xterm_cells(
    terminal: *const TerminalCore,
    metadata: *mut TerminalSnapshot,
    destination: *mut u32,
    destination_word_capacity: usize,
) -> usize {
    let Some(terminal) = terminal.as_ref() else {
        return 0;
    };
    if let Some(metadata) = metadata.as_mut() {
        *metadata = terminal.snapshot_metadata();
    }

    const WORDS_PER_CELL: usize = 5;
    let required = terminal.cells.len() * WORDS_PER_CELL;
    if destination.is_null() || destination_word_capacity < required {
        return required;
    }

    let output = std::slice::from_raw_parts_mut(destination, required);
    let words_per_row = terminal.columns * WORDS_PER_CELL;
    for row in 0..terminal.rows {
        let source = terminal.index(row, 0);
        pack_xterm_cells(
            &terminal.cells[source..source + terminal.columns],
            &mut output[row * words_per_row..(row + 1) * words_per_row],
        );
    }
    required
}

/// Updates a retained complete render snapshot, packing only rows whose
/// revisions changed. The revision array belongs to this destination, never
/// to a global consumer, so skipped frames and multiple renderers are safe.
///
/// # Safety
/// All non-null pointers must refer to disjoint, suitably sized allocations.
/// Metadata, cells and revisions must be retained together between calls.
/// Zero revisions whenever destination storage is replaced. Terminal access
/// must be externally serialized, as for the complete snapshot API.
#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_snapshot_xterm_cells_incremental(
    terminal: *const TerminalCore,
    metadata: *mut TerminalSnapshot,
    destination: *mut u32,
    destination_word_capacity: usize,
    row_revisions: *mut u64,
    revision_capacity: usize,
    force_full: u32,
) -> usize {
    let Some(terminal) = terminal.as_ref() else {
        return 0;
    };
    let next = terminal.snapshot_metadata();
    let Some(metadata) = metadata.as_mut() else {
        return terminal.cells.len() * 5;
    };
    let shape_changed =
        force_full != 0 || metadata.columns != next.columns || metadata.rows != next.rows;
    let required = terminal.cells.len() * 5;
    // Capacity probes never acknowledge revisions. The caller forces a full
    // rebuild on retry, since storage or dimensions may have changed.
    if destination.is_null()
        || destination_word_capacity < required
        || row_revisions.is_null()
        || revision_capacity < terminal.rows
    {
        *metadata = next;
        return required;
    }
    let output = std::slice::from_raw_parts_mut(destination, required);
    let revisions = std::slice::from_raw_parts_mut(row_revisions, terminal.rows);
    let words_per_row = terminal.columns * 5;
    for (row, revision) in revisions.iter_mut().enumerate() {
        let current = terminal.row_revisions[row];
        if !shape_changed && *revision == current {
            continue;
        }
        let source = terminal.index(row, 0);
        pack_xterm_cells(
            &terminal.cells[source..source + terminal.columns],
            &mut output[row * words_per_row..(row + 1) * words_per_row],
        );
        *revision = current;
    }
    *metadata = next;
    required
}

#[no_mangle]
pub unsafe extern "C" fn ssterm_terminal_history_xterm_cells(
    terminal: *const TerminalCore,
    start_row: u32,
    row_count: u32,
    destination: *mut u32,
    destination_word_capacity: usize,
) -> usize {
    let Some(terminal) = terminal.as_ref() else {
        return 0;
    };
    let start = min(start_row as usize, terminal.scrollback_len);
    let rows = min(row_count as usize, terminal.scrollback_len - start);
    const WORDS_PER_CELL: usize = 5;
    let required = rows * terminal.columns * WORDS_PER_CELL;
    if required == 0 || destination.is_null() || destination_word_capacity < required {
        return required;
    }
    let output = std::slice::from_raw_parts_mut(destination, required);
    let words_per_row = terminal.columns * WORDS_PER_CELL;
    for logical_row in 0..rows {
        let ring_row =
            (terminal.scrollback_head + start + logical_row) % terminal.max_scrollback_rows;
        let cell_start = ring_row * terminal.columns;
        pack_xterm_cells(
            &terminal.scrollback[cell_start..cell_start + terminal.columns],
            &mut output[logical_row * words_per_row..(logical_row + 1) * words_per_row],
        );
    }
    required
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal created by this
/// library and must not be concurrently mutated.
pub unsafe extern "C" fn ssterm_terminal_scrollback_rows(terminal: *const TerminalCore) -> u32 {
    let Some(terminal) = terminal.as_ref() else {
        return 0;
    };
    terminal.scrollback_len as u32
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal created by this
/// library. The returned string is borrowed and invalid after mutation or
/// destruction of that terminal.
pub unsafe extern "C" fn ssterm_terminal_title(terminal: *const TerminalCore) -> *const c_char {
    terminal
        .as_ref()
        .map(|value| value.title.as_ptr())
        .unwrap_or(std::ptr::null())
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal created by this
/// library. The returned string is borrowed and invalid after mutation or
/// destruction of that terminal.
pub unsafe extern "C" fn ssterm_terminal_working_directory(
    terminal: *const TerminalCore,
) -> *const c_char {
    terminal
        .as_ref()
        .map(|value| value.working_directory.as_ptr())
        .unwrap_or(std::ptr::null())
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_hyperlink_count(terminal: *const TerminalCore) -> u32 {
    terminal
        .as_ref()
        .map_or(0, |value| value.hyperlinks.len() as u32)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_hyperlink_epoch(terminal: *const TerminalCore) -> u64 {
    terminal.as_ref().map_or(0, |value| value.hyperlink_epoch)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_grapheme_count(terminal: *const TerminalCore) -> u32 {
    terminal
        .as_ref()
        .map_or(0, |value| value.graphemes.len() as u32)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_grapheme_epoch(terminal: *const TerminalCore) -> u64 {
    terminal.as_ref().map_or(0, |value| value.grapheme_epoch)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
/// `destination` must be writable for `capacity` bytes when non-null.
pub unsafe extern "C" fn ssterm_terminal_grapheme(
    terminal: *const TerminalCore,
    id: u32,
    destination: *mut c_char,
    capacity: usize,
) -> usize {
    if id == 0 {
        return 0;
    }
    let Some(cluster) = terminal
        .as_ref()
        .and_then(|value| value.graphemes.get(id.saturating_sub(1) as usize))
    else {
        return 0;
    };
    let bytes = cluster.as_bytes();
    if !destination.is_null() && capacity >= bytes.len() {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), destination as *mut u8, bytes.len());
        if capacity > bytes.len() {
            *destination.add(bytes.len()) = 0;
        }
    }
    bytes.len()
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_shell_marks_epoch(terminal: *const TerminalCore) -> u64 {
    terminal.as_ref().map_or(0, |value| value.shell_marks_epoch)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
/// `destination` must be writable for `capacity` `ShellCommandMark` entries
/// when non-null.
pub unsafe extern "C" fn ssterm_terminal_shell_marks(
    terminal: *const TerminalCore,
    destination: *mut ShellCommandMark,
    capacity: usize,
) -> usize {
    let Some(terminal) = terminal.as_ref() else {
        return 0;
    };
    let exported = terminal.export_shell_marks();
    let count = exported.len();
    if !destination.is_null() && capacity >= count && count > 0 {
        std::ptr::copy_nonoverlapping(exported.as_ptr(), destination, count);
    }
    count
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
/// `destination` must be writable for `capacity` bytes when non-null.
pub unsafe extern "C" fn ssterm_terminal_hyperlink(
    terminal: *const TerminalCore,
    id: u32,
    destination: *mut c_char,
    capacity: usize,
) -> usize {
    if id == 0 {
        return 0;
    }
    let Some(link) = terminal
        .as_ref()
        .and_then(|value| value.hyperlinks.get(id.saturating_sub(1) as usize))
    else {
        return 0;
    };
    let bytes = link.as_bytes();
    if !destination.is_null() && capacity >= bytes.len() {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), destination as *mut u8, bytes.len());
        if capacity > bytes.len() {
            *destination.add(bytes.len()) = 0;
        }
    }
    bytes.len()
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_kitty_keyboard_flags(
    terminal: *const TerminalCore,
) -> u32 {
    terminal
        .as_ref()
        .map_or(0, |value| value.kitty_keyboard_flags)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_modify_other_keys(terminal: *const TerminalCore) -> u32 {
    terminal
        .as_ref()
        .map_or(0, |value| u32::from(value.modify_other_keys))
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_mouse_pixel_mode(terminal: *const TerminalCore) -> u32 {
    terminal
        .as_ref()
        .map_or(0, |value| u32::from(value.mouse_pixel_mode))
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
pub unsafe extern "C" fn ssterm_terminal_color_epoch(terminal: *const TerminalCore) -> u64 {
    terminal.as_ref().map_or(0, |value| value.color_epoch)
}
#[no_mangle]
/// # Safety
///
/// `terminal` must be null or point to a live terminal from this library.
/// `destination` must be writable for 259 uint32 values when non-null.
/// The first 256 entries are palette overrides, followed by foreground,
/// background and cursor overrides. `u32::MAX` means "use the theme value".
pub unsafe extern "C" fn ssterm_terminal_color_overrides(
    terminal: *const TerminalCore,
    destination: *mut u32,
    capacity: usize,
) -> usize {
    const REQUIRED: usize = 259;
    let Some(terminal) = terminal.as_ref() else {
        return REQUIRED;
    };
    if !destination.is_null() && capacity >= REQUIRED {
        let output = std::slice::from_raw_parts_mut(destination, REQUIRED);
        output[..256].copy_from_slice(&terminal.palette_overrides);
        output[256] = terminal.foreground_override;
        output[257] = terminal.background_override;
        output[258] = terminal.cursor_override;
    }
    REQUIRED
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn incremental_render_matches_full_rebuild_across_chunk_boundaries() {
        let stream = concat!(
            "old top\r\nold bottom\r\nthird",
            "\x1b[?2026h\x1b[1;1H\x1b[2Kfresh",
            "\x1b[2;1H\x1b[2K中😀\x1b[?2026l",
            "\x1b[31m\x1b[1;1HRED\x1b[0m",
            "\x1b[2;3H\x1b[@X\x1b[P\x1b[X",
            "\x1b[2J\x1b[Hone\r\ntwo\r\nthree\r\nfour\r\nfive",
            "\x1b[2;4r\x1b[S\x1b[T\x1b[r",
            "\x1b[?1049hALT\x1b[2J\x1b[?1049l",
            "\x1b[1;1H\x1b[J\x1b[3;1H\x1b[1J\x1bcEND"
        )
        .as_bytes();
        for chunk_size in [1, 2, 3, 7, 31, stream.len()] {
            let mut terminal = TerminalCore::new(12, 5);
            let mut metadata = TerminalSnapshot::default();
            let mut versions = vec![0; 8];
            let mut actual = vec![0; 20 * 8 * 5];
            let mut expected = actual.clone();
            for (i, chunk) in stream.chunks(chunk_size).enumerate() {
                terminal.feed(chunk);
                // Skip intermediate publications, just as synchronized output
                // and frame coalescing do. Versions must retain all damage.
                if i % 3 != 0 && i + 1 != stream.chunks(chunk_size).len() {
                    continue;
                }
                if i % 9 == 0 {
                    terminal.resize(if i % 2 == 0 { 16 } else { 12 }, 5);
                }
                let required = unsafe {
                    ssterm_terminal_snapshot_xterm_cells_incremental(
                        &terminal,
                        &mut metadata,
                        actual.as_mut_ptr(),
                        actual.len(),
                        versions.as_mut_ptr(),
                        versions.len(),
                        0,
                    )
                };
                let mut full_metadata = TerminalSnapshot::default();
                unsafe {
                    ssterm_terminal_snapshot_xterm_cells(
                        &terminal,
                        &mut full_metadata,
                        expected.as_mut_ptr(),
                        expected.len(),
                    );
                }
                assert_eq!(metadata, full_metadata);
                assert_eq!(
                    &actual[..required],
                    &expected[..required],
                    "chunk size {chunk_size}, publication {i}"
                );
            }
        }
    }

    #[test]
    fn shrinking_alternate_screen_keeps_copies_within_the_new_grid() {
        let mut terminal = TerminalCore::new(12, 5);
        terminal.feed(b"main\x1b[?1049halt");
        terminal.resize(12, 3);
        assert_eq!(terminal.row_text(0), "alt");
        terminal.feed(b"\x1b[?1049l");
        assert_eq!(terminal.row_text(0), "main");
    }

    #[test]
    fn incremental_render_matches_rebuild_during_mixed_terminal_operations() {
        let operations: &[&[u8]] = &[
            b"abc",
            "中😀".as_bytes(),
            b"\r\n",
            b"\x1bM",
            b"\x1b[H",
            b"\x1b[2J",
            b"\x1b[J",
            b"\x1b[1J",
            b"\x1b[K",
            b"\x1b[1K",
            b"\x1b[2K",
            b"\x1b[2;3H",
            b"\x1b[4;6H",
            b"\x1b[2@",
            b"\x1b[2P",
            b"\x1b[2X",
            b"\x1b[L",
            b"\x1b[M",
            b"\x1b[S",
            b"\x1b[T",
            b"\x1b[2;4r",
            b"\x1b[r",
            b"\x1b[?1049h",
            b"\x1b[?1049l",
            b"\x1bc",
            b"\x1b[31;4m",
            b"\x1b[0m",
            b"\x1b[?7l",
            b"\x1b[?7h",
            b"\x1b[4h",
            b"\x1b[4l",
            "▶\u{fe0f}".as_bytes(),
            "⏸\u{fe0e}".as_bytes(),
            b"\x1b[!p",
        ];
        let mut terminal = TerminalCore::new(12, 5);
        let mut metadata = TerminalSnapshot::default();
        let mut versions = vec![0; 8];
        let mut actual = vec![0; 20 * 8 * 5];
        let mut expected = actual.clone();
        let mut seed = 0x1234_abcd_u32;
        for step in 0..1024 {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            let operation = operations[seed as usize % operations.len()];
            for chunk in operation.chunks(1 + (seed as usize % 4)) {
                terminal.feed(chunk);
            }
            if step % 17 == 0 {
                terminal.resize(8 + seed as usize % 12, 4 + seed as usize % 4);
            }
            if step % 3 == 0 {
                continue;
            }
            let required = unsafe {
                ssterm_terminal_snapshot_xterm_cells_incremental(
                    &terminal,
                    &mut metadata,
                    actual.as_mut_ptr(),
                    actual.len(),
                    versions.as_mut_ptr(),
                    versions.len(),
                    0,
                )
            };
            let mut full_metadata = TerminalSnapshot::default();
            unsafe {
                ssterm_terminal_snapshot_xterm_cells(
                    &terminal,
                    &mut full_metadata,
                    expected.as_mut_ptr(),
                    expected.len(),
                );
            }
            assert_eq!(metadata, full_metadata);
            assert_eq!(&actual[..required], &expected[..required], "step {step}");
        }
    }

    #[test]
    fn incremental_render_tracks_each_consumer_and_preserves_damage() {
        let mut terminal = TerminalCore::new(8, 3);
        let mut metadata = TerminalSnapshot::default();
        let mut versions = vec![0; 3];
        let mut words = vec![0; 8 * 3 * 5];
        let capture = |terminal: &TerminalCore,
                       metadata: &mut TerminalSnapshot,
                       versions: &mut Vec<u64>,
                       words: &mut Vec<u32>| unsafe {
            ssterm_terminal_snapshot_xterm_cells_incremental(
                terminal,
                metadata,
                words.as_mut_ptr(),
                words.len(),
                versions.as_mut_ptr(),
                versions.len(),
                0,
            )
        };
        capture(&terminal, &mut metadata, &mut versions, &mut words);
        let initial = versions.clone();
        terminal.feed(b"\x1b[2;1HX");
        terminal.feed(b"\x1b[3;1H"); // last feed changes only the cursor
        capture(&terminal, &mut metadata, &mut versions, &mut words);
        assert_eq!(initial[0], versions[0]);
        assert_ne!(initial[1], versions[1]);
        assert_eq!(initial[2], versions[2]);
        assert_eq!(words[8 * 5 + 3] & 0x3fffff, b'X' as u32);
        let mut other_metadata = TerminalSnapshot::default();
        let mut other_versions = vec![0; 3];
        let mut other_words = vec![0; words.len()];
        capture(
            &terminal,
            &mut other_metadata,
            &mut other_versions,
            &mut other_words,
        );
        assert_eq!(other_words, words);
        // Capacity probes must not acknowledge any pending changes.
        terminal.feed(b"Y");
        let before = versions.clone();
        unsafe {
            ssterm_terminal_snapshot_xterm_cells_incremental(
                &terminal,
                &mut metadata,
                words.as_mut_ptr(),
                1,
                versions.as_mut_ptr(),
                versions.len(),
                0,
            );
        }
        assert_eq!(versions, before);
        capture(&terminal, &mut metadata, &mut versions, &mut words);
        assert_ne!(versions[2], before[2]);
        terminal.feed(b"\x1b[?1049hretained");
        capture(&terminal, &mut metadata, &mut versions, &mut words);
        terminal.feed(b"\x1b[?1049h");
        capture(&terminal, &mut metadata, &mut versions, &mut words);
        assert!(words.iter().all(|word| *word == 0));
    }

    #[test]
    fn disabled_autowrap_overwrites_the_last_column_instead_of_wrapping() {
        let mut terminal = TerminalCore::new(4, 3);
        terminal.feed(b"\x1b[?7labcdef");
        assert_eq!(terminal.row_text(0), "abcf");
        assert_eq!(terminal.row_text(1), "");
        assert_eq!(terminal.cursor_row, 0);
    }

    #[test]
    fn repeat_previous_character_repeats_the_last_glyph() {
        let mut terminal = TerminalCore::new(8, 2);
        terminal.feed(b"ab\x1b[3b");
        assert_eq!(terminal.row_text(0), "abbbb");
        terminal.feed(b"\x1b[0b");
        assert_eq!(terminal.row_text(0), "abbbbb");
    }

    #[test]
    fn selective_erase_spares_protected_characters() {
        let mut terminal = TerminalCore::new(8, 2);
        terminal.feed(b"12\x1b[1\"q34\x1b[0\"q56");
        assert_eq!(terminal.row_text(0), "123456");

        terminal.feed(b"\x1b[1;1H\x1b[?K");
        assert_eq!(terminal.row_text(0), "  34");

        terminal.feed(b"\x1b[1;1H\x1b[K");
        assert_eq!(terminal.row_text(0), "");
    }

    #[test]
    fn decsc_restores_the_selective_erase_attribute() {
        let mut terminal = TerminalCore::new(8, 2);
        terminal.feed(b"\x1b[1\"q\x1b[s\x1b[0\"qAB\x1b[u\x1b[1;5HCD");
        terminal.feed(b"\x1b[1;1H\x1b[?2K");
        assert_eq!(terminal.row_text(0), "    CD");
    }

    #[test]
    fn understands_eight_bit_index_next_line_and_reverse_index() {
        let mut terminal = TerminalCore::new(8, 3);
        terminal.feed(b"abc\x84");
        assert_eq!(terminal.cursor_row, 1);
        assert_eq!(terminal.cursor_col, 3);
        terminal.feed(b"\x85");
        assert_eq!(terminal.cursor_row, 2);
        assert_eq!(terminal.cursor_col, 0);
        terminal.feed(b"\x8d");
        assert_eq!(terminal.cursor_row, 1);

        let row = terminal.row_text(1);
        terminal.feed(&[0x8e, 0x8f]);
        assert_eq!(terminal.row_text(1), row);
    }

    #[test]
    fn screen_alignment_fills_the_grid_with_e() {
        let mut terminal = TerminalCore::new(4, 2);
        terminal.feed(b"\x1b#8");
        assert_eq!(terminal.row_text(0), "EEEE");
        assert_eq!(terminal.row_text(1), "EEEE");
        assert_eq!((terminal.cursor_row, terminal.cursor_col), (0, 0));
    }

    #[test]
    fn invalid_scroll_region_falls_back_to_the_full_screen() {
        let mut terminal = TerminalCore::new(8, 4);
        terminal.feed(b"\x1b[3;2r");
        assert_eq!(terminal.margin_top, 0);
        assert_eq!(terminal.margin_bottom, 3);
    }

    #[test]
    fn decst8c_resets_tab_stops_to_every_eight_columns() {
        let mut terminal = TerminalCore::new(20, 2);
        terminal.feed(b"\x1b[3g\x1b[?5W");
        for column in 0..20 {
            assert_eq!(terminal.tab_stops[column], column % 8 == 0);
        }
    }

    #[test]
    fn shift_columns_and_ecma_scroll_down() {
        let mut terminal = TerminalCore::new(5, 2);
        terminal.feed(b"abcde\r\nfghij");
        terminal.feed(b"\x1b[2 @");
        assert_eq!(terminal.row_text(0), "cde");
        assert_eq!(terminal.row_text(1), "hij");

        terminal.feed(b"\x1b[2 A");
        assert_eq!(terminal.row_text(0), "  cde");
        assert_eq!(terminal.row_text(1), "  hij");
    }

    #[test]
    fn back_and_forward_index_shift_at_the_margins() {
        let mut terminal = TerminalCore::new(5, 2);
        terminal.feed(b"abcde\x1b[1;1H\x1b6");
        assert_eq!(terminal.row_text(0), " abcd");
        assert_eq!(terminal.cursor_col, 0);

        terminal.feed(b"\x1b[1;5H\x1b9");
        assert_eq!(terminal.row_text(0), "abcd");
        assert_eq!(terminal.cursor_col, 4);
    }

    #[test]
    fn extended_scroll_sequences_do_not_misfire_on_other_commands() {
        let mut terminal = TerminalCore::new(5, 3);
        terminal.feed(b"one\r\ntwo\r\nthree");
        terminal.feed(b"\x1b[1;2;3;4;5T");
        assert_eq!(terminal.row_text(0), "one");
        assert_eq!(terminal.row_text(1), "two");

        terminal.feed(b"\x1b[^");
        assert_eq!(terminal.row_text(0), "");
        assert_eq!(terminal.row_text(1), "one");
    }

    #[test]
    fn handles_text_controls_and_scroll() {
        let mut terminal = TerminalCore::new(4, 2);
        terminal.feed(b"abcd\r\nefgh");
        assert_eq!(terminal.row_text(0), "abcd");
        assert_eq!(terminal.row_text(1), "efgh");
        assert_eq!(terminal.cursor_row, 1);
    }
    #[test]
    fn preserves_split_escape_and_osc7() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"a\x1b[");
        terminal.feed(b"2;3Hb\x1b]7;file:///tmp\x1b");
        let update = terminal.feed(b"\\");
        assert_eq!(terminal.row_text(1), "  b");
        assert!(update.working_directory_changed != 0);
        assert_eq!(terminal.working_directory.to_str().unwrap(), "file:///tmp");
    }
    #[test]
    fn resize_keeps_visible_cells() {
        let mut terminal = TerminalCore::new(4, 2);
        terminal.feed(b"abcd");
        terminal.resize(2, 3);
        assert_eq!(terminal.row_text(0), "ab");
    }

    #[test]
    fn resize_keeps_initial_screen_content_at_the_first_row() {
        let mut terminal = TerminalCore::new(4, 3);
        terminal.feed(b"aaaa\r\nbbbb\r\ncccc");
        terminal.resize(4, 5);
        assert_eq!(terminal.row_text(0), "aaaa");
        assert_eq!(terminal.row_text(1), "bbbb");
        assert_eq!(terminal.row_text(2), "cccc");
        assert_eq!(terminal.cursor_row, 2);
    }

    #[test]
    fn resize_restores_rows_hidden_by_a_shorter_viewport() {
        let mut terminal = TerminalCore::with_scrollback(4, 4, 8);
        terminal.feed(b"aaaa\r\nbbbb\r\ncccc\r\ndddd");

        terminal.resize(4, 2);
        assert_eq!(terminal.row_text(0), "cccc");
        assert_eq!(terminal.row_text(1), "dddd");
        assert_eq!(terminal.scrollback_len, 2);

        terminal.resize(4, 4);
        assert_eq!(terminal.row_text(0), "aaaa");
        assert_eq!(terminal.row_text(1), "bbbb");
        assert_eq!(terminal.row_text(2), "cccc");
        assert_eq!(terminal.row_text(3), "dddd");
        assert_eq!(terminal.scrollback_len, 0);
        assert_eq!(terminal.cursor_row, 3);
    }

    #[test]
    fn resize_shorter_keeps_top_content_when_cursor_is_already_visible() {
        let mut terminal = TerminalCore::with_scrollback(4, 4, 8);
        terminal.feed(b"top");

        terminal.resize(4, 2);
        assert_eq!(terminal.row_text(0), "top");
        assert_eq!(terminal.row_text(1), "");
        assert_eq!(terminal.scrollback_len, 0);
        assert_eq!(terminal.cursor_row, 0);
    }

    #[test]
    fn resize_reflows_columns_instead_of_discarding_the_right_side() {
        let mut terminal = TerminalCore::with_scrollback(8, 2, 8);
        terminal.feed(b"abcdefgh");

        terminal.resize(4, 2);
        assert_eq!(terminal.row_text(0), "abcd");
        assert_eq!(terminal.row_text(1), "efgh");
        assert_eq!(terminal.scrollback_len, 0);

        terminal.resize(8, 2);
        assert_eq!(terminal.row_text(0), "abcdefgh");
        assert_eq!(terminal.row_text(1), "");
    }

    #[test]
    fn resize_does_not_merge_hard_newlines() {
        let mut terminal = TerminalCore::with_scrollback(4, 3, 8);
        terminal.feed(b"abcd\r\nefgh");
        terminal.resize(8, 3);
        assert_eq!(terminal.row_text(0), "abcd");
        assert_eq!(terminal.row_text(1), "efgh");
    }

    #[test]
    fn resize_round_trip_preserves_separate_output_lines() {
        let mut terminal = TerminalCore::with_scrollback(8, 4, 8);
        terminal.feed(b"abcdef\r\nxy\r\n");

        terminal.resize(4, 4);
        terminal.resize(8, 4);

        assert_eq!(terminal.row_text(0), "abcdef");
        assert_eq!(terminal.row_text(1), "xy");
    }
    #[test]
    fn preserves_utf8_across_pty_chunks() {
        let mut terminal = TerminalCore::new(8, 1);
        terminal.feed(&[0xe4, 0xbd]); // first two bytes of 你
        assert_eq!(terminal.row_text(0), "");
        terminal.feed(&[0xa0]);
        assert_eq!(terminal.row_text(0), "你");
    }

    #[test]
    fn preserves_cjk_at_every_pty_chunk_boundary() {
        let text = "各体检机构体检项目详情";
        let bytes = text.as_bytes();
        for split in 1..bytes.len() {
            let mut terminal = TerminalCore::new(32, 1);
            terminal.feed(&bytes[..split]);
            terminal.feed(&bytes[split..]);
            assert_eq!(terminal.row_text(0), text, "split at byte {split}");
        }
    }

    #[test]
    fn preserves_cjk_when_pty_delivers_one_byte_at_a_time() {
        let text = "各体检机构体检项目详情";
        let mut terminal = TerminalCore::new(32, 1);
        for byte in text.as_bytes() {
            terminal.feed(std::slice::from_ref(byte));
        }
        assert_eq!(terminal.row_text(0), text);
    }

    #[test]
    fn kitty_graphics_apc_payload_never_reaches_the_screen() {
        let mut terminal = TerminalCore::new(80, 1);
        // Claude Code emits its status artwork through the Kitty graphics
        // protocol. We do not render it, but its encoded parameters must not
        // be mistaken for ordinary terminal text.
        terminal.feed(b"before\x1b_Gi=No,exitv=1,a=q,t=d,f=24;AAAA\x1b\\after");
        assert_eq!(terminal.row_text(0), "beforeafter");
    }

    #[test]
    fn ignores_c1_apc_pm_and_sos_strings() {
        let mut terminal = TerminalCore::new(80, 1);
        terminal.feed(b"a\x9fapc\x9cb\x9epm\x9cc\x98sos\x9cd");
        assert_eq!(terminal.row_text(0), "abcd");
    }

    #[test]
    fn osc_titles_containing_cjk_st_bytes_stay_consumed() {
        // Captured from a real zsh + syntax-highlighting accept-line redraw:
        // the echo, four backspaces over the wide cells, the styled repaint,
        // zle's cursor cleanup, and OSC 2/1 titles whose 菜 (E8 8F 9C) and
        // 单 (E5 8D 95) payload must never reach the screen even though the
        // 0x9C byte is also the 8-bit ST terminator.
        let stream: &[u8] = b"\x1b[?2004h\xe8\x8f\x9c\xe5\x8d\x95\x08\x08\x08\x08\
\x1b[1m\x1b[31m\xe8\x8f\x9c\x1b[1m\x1b[31m\x1b[1m\x1b[31m\xe5\x8d\x95\
\x1b[0m\x1b[39m\x1b[1m\x1b[31m\x1b[0m\x1b[39m\x1b[?1l\x1b>\x1b[?2004l\
\x0d\x0d\x0a\x1b[J\x1b[A\x1b[30C\x0d\x0d\x0a\
\x1b]2;\xe8\x8f\x9c\xe5\x8d\x95\x07\x1b]1;\xe8\x8f\x9c\xe5\x8d\x95\x07\
zsh: command not found: \xe8\x8f\x9c\xe5\x8d\x95\x0d\x0a";
        let mut terminal = TerminalCore::new(120, 4);
        terminal.feed(stream);
        assert_eq!(terminal.row_text(0), "菜单");
        assert_eq!(terminal.row_text(1), "zsh: command not found: 菜单");
        assert_eq!(terminal.row_text(2), "");
        assert_eq!(terminal.title.to_string_lossy(), "菜单");
    }

    #[test]
    fn osc_directory_titles_survive_cjk_st_continuation_bytes() {
        // Captured after `cd 集团安排的体检机构`: the OSC 2 title, OSC 1 short
        // title, and OSC 7 cwd all contain 机 (E6 9C BA), whose middle byte
        // 0x9C must not terminate the string and leak the remaining title
        // bytes onto the prompt row.
        let stream: &[u8] = b"\
\x1b]2;illya@host/tmp/\xe5\x90\x84\xe4\xbd\x93\xe6\xa3\x80\xe6\x9c\xba\xe6\x9e\x84/\xe9\x9b\x86\xe5\x9b\xa2\xe5\xae\x89\xe6\x8e\x92\xe7\x9a\x84\xe4\xbd\x93\xe6\xa3\x80\xe6\x9c\xba\xe6\x9e\x84\x07\
\x1b]1;..\xe6\x8e\x92\xe7\x9a\x84\xe4\xbd\x93\xe6\xa3\x80\xe6\x9c\xba\xe6\x9e\x84\x07\
\x1b]7;file://host/tmp/%E9%9B\x86%E5%9B%A2\x1b\x5c\
\x0d\x1b[0m\x1b[27m\x1b[24m\x1b[J\x1b[01;32m\xe2\x9e\x9c  ";
        let mut terminal = TerminalCore::new(120, 4);
        terminal.feed(stream);
        assert_eq!(terminal.row_text(0), "➜");
        assert!(
            !terminal.row_text(0).contains('\u{fffd}'),
            "title bytes leaked into the row"
        );
        // The OSC 1 short title runs after OSC 2 and wins; both contain 机
        // and both must have been consumed whole.
        assert_eq!(terminal.title.to_string_lossy(), "..排的体检机构");
    }

    #[test]
    fn standalone_8bit_st_still_terminates_strings() {
        let mut terminal = TerminalCore::new(20, 2);
        terminal.feed(b"\x1b]2;hello\x9cX");
        assert_eq!(terminal.row_text(0), "X");
        assert_eq!(terminal.title.to_string_lossy(), "hello");

        let mut dcs = TerminalCore::new(20, 2);
        dcs.feed("\u{1b}P1;2;q菜\u{1b}\\Y".as_bytes());
        assert_eq!(dcs.row_text(0), "Y");
    }

    #[test]
    fn combining_marks_and_zwj_do_not_consume_cells() {
        let mut terminal = TerminalCore::new(12, 1);
        terminal.feed("e\u{301}\u{200d}X".as_bytes());
        assert_eq!(terminal.row_text(0), "e\u{301}\u{200d}X");
        assert_eq!(terminal.cursor_col, 2);

        // ZWJ emoji sequence joins into one wide cell.
        let mut emoji = TerminalCore::new(12, 1);
        emoji.feed("👩\u{200d}💻Z".as_bytes());
        assert_eq!(emoji.row_text(0), "👩\u{200d}💻Z");
        assert_eq!(emoji.cursor_col, 3);
    }

    #[test]
    fn supplementary_cjk_is_double_width() {
        let mut terminal = TerminalCore::new(4, 1);
        terminal.feed("𠀀X".as_bytes());
        assert_eq!(terminal.cursor_col, 3);
        assert_eq!(terminal.cells[terminal.index(0, 0)].width, 2);
    }

    #[test]
    fn text_check_mark_is_narrow_until_emoji_presentation_is_selected() {
        let mut terminal = TerminalCore::new(4, 1);
        terminal.feed("✔X".as_bytes());
        assert_eq!(terminal.cursor_col, 2);
        assert_eq!(terminal.cells[terminal.index(0, 0)].width, 1);

        terminal.feed("\r✔\u{fe0f}X".as_bytes());
        assert_eq!(terminal.cursor_col, 3);
        assert_eq!(terminal.cells[terminal.index(0, 0)].width, 2);
        assert_eq!(terminal.cells[terminal.index(0, 1)].width, 0);
    }

    #[test]
    fn text_presentation_pause_symbol_does_not_leave_redraw_artifacts() {
        let mut terminal = TerminalCore::new(12, 1);
        terminal.feed("⏸\x1b[1Cabc)".as_bytes());
        assert_eq!(terminal.cursor_col, 6);

        terminal.feed(b"\r      ");
        assert_eq!(terminal.row_text(0), "");
    }

    #[test]
    fn bare_media_controls_follow_reference_terminal_widths() {
        for symbol in ['⏭', '⏮', '⏯', '⏱', '⏲', '⏸', '⏹', '⏺'] {
            let mut terminal = TerminalCore::new(4, 1);
            terminal.feed(format!("{symbol}X").as_bytes());
            assert_eq!(terminal.cursor_col, 2, "{symbol}");
        }
    }

    #[test]
    fn width_policy_and_variation_selectors_match_dart_semantics() {
        let mut terminal = TerminalCore::new(10, 1);
        terminal.feed("※".as_bytes());
        assert_eq!(terminal.cursor_col, 1);
        terminal.width_legacy = false;
        terminal.ambiguous_double_width = true;
        terminal.feed("\r※".as_bytes());
        assert_eq!(terminal.cursor_col, 2);

        terminal.feed("\r⏸\u{fe0f}X".as_bytes());
        assert_eq!(terminal.cursor_col, 3);
        assert_eq!(terminal.cells[terminal.index(0, 0)].width, 2);

        terminal.feed("\r✔\u{fe0e}X".as_bytes());
        assert_eq!(terminal.cursor_col, 2);
        assert_eq!(terminal.cells[terminal.index(0, 0)].width, 1);

        terminal.width_legacy = true;
        terminal.feed("\r✔X".as_bytes());
        assert_eq!(terminal.cursor_col, 2);
    }

    #[test]
    fn editing_wide_cells_clears_orphan_continuations() {
        let mut terminal = TerminalCore::new(4, 1);
        terminal.feed("你X".as_bytes());
        terminal.feed(b"\x1b[1;1H\x1b[P");
        assert_eq!(terminal.row_text(0), " X");
        assert_eq!(terminal.cells[terminal.index(0, 0)].width, 0);
        assert_eq!(terminal.cells[terminal.index(0, 0)].codepoint, 0);
    }

    #[test]
    fn retains_bounded_scrollback_rows() {
        let mut terminal = TerminalCore::with_scrollback(2, 2, 1);
        terminal.feed(b"aa\r\nbb\r\ncc");
        assert_eq!(terminal.scrollback_len, 1);
        assert_eq!(terminal.scrollback[0].codepoint, 'a' as u32);
    }

    #[test]
    fn plain_line_flood_fast_forward_matches_incremental_parsing() {
        let mut input = Vec::new();
        let mut lines = Vec::new();
        for value in 1..=1000 {
            let line = format!("{value}\r\n");
            input.extend_from_slice(line.as_bytes());
            lines.push(line);
        }

        let mut fast = TerminalCore::with_scrollback(8, 4, 6);
        let mut incremental = TerminalCore::with_scrollback(8, 4, 6);
        fast.feed(&input);
        for line in lines {
            incremental.feed(line.as_bytes());
        }

        assert_eq!(fast.cursor_col, incremental.cursor_col);
        assert_eq!(fast.cursor_row, incremental.cursor_row);
        assert_eq!(fast.scrollback_len, incremental.scrollback_len);
        assert_eq!(fast.scrollback_sequence, incremental.scrollback_sequence);
        for row in 0..fast.rows {
            assert_eq!(fast.row_text(row), incremental.row_text(row));
        }
        for row in 0..fast.scrollback_len {
            let fast_row = (fast.scrollback_head + row) % fast.max_scrollback_rows;
            let incremental_row =
                (incremental.scrollback_head + row) % incremental.max_scrollback_rows;
            let fast_start = fast_row * fast.columns;
            let incremental_start = incremental_row * incremental.columns;
            assert_eq!(
                &fast.scrollback[fast_start..fast_start + fast.columns],
                &incremental.scrollback[incremental_start..incremental_start + incremental.columns],
            );
        }
    }

    fn continues(terminal: &TerminalCore, row: usize) -> bool {
        terminal.cells[terminal.index(row, 0)].reserved[0] & 1 != 0
    }

    #[test]
    fn wide_char_that_does_not_fit_soft_wraps_the_row() {
        let mut terminal = TerminalCore::new(5, 3);
        terminal.feed(b"\x1b[1;5Hz\x1b[H");
        terminal.feed("abcd好".as_bytes());
        assert!(continues(&terminal, 0));
        // The column the wide character skipped holds no stale text.
        assert_eq!(
            terminal.cells[terminal.index(0, 4)],
            TerminalCell::default()
        );
        assert_eq!(terminal.row_text(1), "好");
    }

    #[test]
    fn erasing_the_end_of_a_row_breaks_its_soft_wrap() {
        for sequence in ["\x1b[K", "\x1b[20X", "\x1b[J"] {
            let mut terminal = TerminalCore::new(10, 3);
            terminal.feed(b"abcdefghijklm\x1b[1;4H");
            assert!(continues(&terminal, 0));
            terminal.feed(sequence.as_bytes());
            assert!(!continues(&terminal, 0), "{sequence:?}");
        }

        let mut terminal = TerminalCore::new(10, 3);
        terminal.feed(b"abcdefghijklm\x1b[1;4H\x1b[2X");
        assert!(continues(&terminal, 0));
    }

    #[test]
    fn erase_scrollback_does_not_erase_visible_cells() {
        let mut terminal = TerminalCore::with_scrollback(2, 2, 2);
        terminal.feed(b"aa\r\nbb\r\ncc");
        assert_eq!(terminal.scrollback_len, 1);
        terminal.feed(b"\x1b[3J");
        assert_eq!(terminal.scrollback_len, 0);
        assert_eq!(terminal.row_text(0), "bb");
        assert_eq!(terminal.row_text(1), "cc");
    }

    #[test]
    fn answers_shell_queries_and_tracks_input_modes() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1b[?1h\x1b[?25l\x1b[?1003h\x1b[?1006h\x1b[?2004h\x1b[?u\x1b[0c");
        let snapshot = terminal.snapshot_metadata();
        assert_ne!(snapshot.mode_flags & MODE_CURSOR_KEYS, 0);
        assert_eq!(snapshot.mode_flags & MODE_CURSOR_VISIBLE, 0);
        assert_ne!(snapshot.mode_flags & MODE_BRACKETED_PASTE, 0);
        assert_eq!(snapshot.mouse_mode, 4);
        assert_eq!(snapshot.mouse_report_mode, 2);
        assert_eq!(terminal.response, b"\x1b[?0u\x1b[?1;2c");
    }

    #[test]
    fn answers_secondary_tertiary_device_attributes_and_mode_queries() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1b[>c\x1b[=c\x1b[?7l\x1b[?2004h\x1b[?999$p");
        assert_eq!(
            terminal.response,
            b"\x1b[>0;10;0c\x1bP!|00000000\x1b\\\x1b[?999;0$y"
        );

        terminal.response.clear();
        terminal.feed(b"\x1b[?7$p\x1b[?2004$p");
        assert_eq!(terminal.response, b"\x1b[?7;2$y\x1b[?2004;1$y");
    }

    #[test]
    fn answers_decqss_with_current_state() {
        let mut terminal = TerminalCore::new(80, 24);
        terminal
            .feed(b"\x1b[1\"q\x1b[5 q\x1bP$qr\x1b\\\x1bP$q\"q\x1b\\\x1bP$q q\x1b\\\x1bP$qm\x1b\\");
        assert_eq!(
            terminal.response,
            b"\x1bP1$r1;24r\x1b\\\x1bP1$r1\"q\x1b\\\x1bP1$r5 q\x1b\\\x1bP1$r0m\x1b\\"
        );
    }

    #[test]
    fn answers_xtgettcap_for_common_capabilities() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1bP+q544e\x1b\\\x1bP+q436f\x1b\\\x1bP+q696e646e\x1b\\");
        assert_eq!(
            terminal.response,
            concat!(
                "\x1bP1+r544e=787465726d2d323536636f6c6f72\x1b\\",
                "\x1bP1+r436f=323536\x1b\\",
                "\x1bP1+r696e646e=1b5b257031256453\x1b\\"
            )
            .as_bytes()
        );

        terminal.response.clear();
        terminal.feed(b"\x1bP+q787878\x1b\\");
        assert_eq!(terminal.response, b"\x1bP0+r\x1b\\");
    }

    #[test]
    fn pushes_pops_and_reports_the_window_title() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1b]0;one\x07\x1b[22t\x1b]0;two\x07\x1b[23t");
        assert_eq!(terminal.title.to_string_lossy(), "one");
        assert!(terminal.title_changed);

        terminal.response.clear();
        terminal.feed(b"\x1b[20t\x1b[21t");
        assert_eq!(terminal.response, b"\x1b]Lone\x1b\\\x1b]lone\x1b\\");
    }

    #[test]
    fn osc8_links_are_stored_once_and_packed_into_cells() {
        let mut terminal = TerminalCore::new(20, 2);
        terminal.feed(b"\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ plain");
        assert_eq!(terminal.hyperlinks, vec!["https://example.com"]);
        assert_eq!(TerminalCore::cell_hyperlink(&terminal.cells[0]), 1);
        assert_eq!(TerminalCore::cell_hyperlink(&terminal.cells[3]), 1);
        assert_eq!(TerminalCore::cell_hyperlink(&terminal.cells[4]), 0);
        assert_eq!(TerminalCore::cell_hyperlink(&terminal.cells[5]), 0);

        let mut packed = vec![0u32; 20 * 2 * 5];
        pack_xterm_cells(&terminal.cells, &mut packed);
        assert_eq!((packed[2] >> HYPERLINK_SHIFT) & 0xfff, 1);
        assert_eq!(packed[2] & ATTR_UNDERLINE, 0);

        terminal.feed(b"\x1b]8;;https://example.com\x1b\\x");
        assert_eq!(terminal.hyperlinks.len(), 1);
        assert_eq!(TerminalCore::cell_hyperlink(&terminal.cells[10]), 1);

        // RIS resets the hyperlink table and bumps the epoch so bridges detect
        // replacement even if the new link count matches the old one.
        let epoch_before = terminal.hyperlink_epoch;
        terminal.feed(b"\x1bc\x1b]8;;https://other.example\x1b\\y\x1b]8;;\x1b\\");
        assert_eq!(terminal.hyperlink_epoch, epoch_before + 1);
        assert_eq!(terminal.hyperlinks, vec!["https://other.example"]);
    }

    #[test]
    fn tracks_modify_other_keys_and_kitty_keyboard_flags() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1b[>4;1m\x1b[>4;2m");
        assert_eq!(terminal.modify_other_keys, 2);
        terminal.feed(b"\x1b[>4m");
        assert_eq!(terminal.modify_other_keys, 0);

        terminal.feed(b"\x1b[>5u");
        assert_eq!(terminal.kitty_keyboard_flags, 5);
        terminal.response.clear();
        terminal.feed(b"\x1b[?u");
        assert_eq!(terminal.response, b"\x1b[?5u");

        terminal.feed(b"\x1b[=3u");
        assert_eq!(terminal.kitty_keyboard_flags, 3);
        terminal.feed(b"\x1b[>2u");
        assert_eq!(terminal.kitty_keyboard_flags, 2);
        terminal.feed(b"\x1b[<u");
        assert_eq!(terminal.kitty_keyboard_flags, 3);

        terminal.feed(b"\x1b[>5u\x1b[?1049h");
        assert_eq!(terminal.kitty_keyboard_flags, 0);
        terminal.feed(b"\x1b[>1u");
        terminal.feed(b"\x1b[?1049l");
        assert_eq!(terminal.kitty_keyboard_flags, 5);
    }

    #[test]
    fn tracks_osc_palette_and_dynamic_color_overrides() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1b]10;#ff0000\x1b\\");
        assert_eq!(terminal.active_foreground(), 0xff0000);
        terminal.response.clear();
        terminal.feed(b"\x1b]10;?\x1b\\");
        assert_eq!(terminal.response, b"\x1b]10;rgb:ffff/0000/0000\x1b\\");
        terminal.feed(b"\x1b]110\x1b\\");
        assert_eq!(terminal.active_foreground(), terminal.foreground_rgb);

        terminal.feed(b"\x1b]4;1;rgb:00/ff/00\x1b\\");
        assert_eq!(terminal.palette_overrides[1], 0x00ff00);
        terminal.response.clear();
        terminal.feed(b"\x1b]4;1;?\x1b\\");
        assert_eq!(terminal.response, b"\x1b]4;1;rgb:0000/ffff/0000\x1b\\");
        terminal.feed(b"\x1b]104;1\x1b\\");
        assert_eq!(terminal.palette_overrides[1], u32::MAX);
    }

    #[test]
    fn tracks_osc133_and_633_shell_marks_and_cwd() {
        let mut terminal = TerminalCore::new(20, 4);
        terminal.feed(
            b"\x1b]133;A\x07$ \x1b]133;B\x07ls\r\n\x1b]133;C\x07file1\r\n\x1b]133;D;0\x07\x1b]633;P;Cwd=/tmp/work\x07",
        );
        let marks = terminal.export_shell_marks();
        assert_eq!(marks.len(), 1);
        assert_eq!(marks[0].prompt_row, 0);
        assert_eq!(marks[0].command_row, 0);
        assert_eq!(marks[0].output_row, 1);
        assert_eq!(marks[0].end_row, 2);
        assert_eq!(marks[0].has_exit_code, 1);
        assert_eq!(marks[0].exit_code, 0);
        assert_eq!(terminal.working_directory.to_string_lossy(), "/tmp/work");

        // Second command with non-zero exit code via OSC 633.
        terminal.feed(b"\x1b]633;A\x07$ \x1b]633;B\x07false\r\n\x1b]633;C\x07\x1b]633;D;1\x07");
        let marks = terminal.export_shell_marks();
        assert_eq!(marks.len(), 2);
        assert_eq!(marks[1].prompt_row, 2);
        assert_eq!(marks[1].exit_code, 1);
    }

    #[test]
    fn osc9_777_and_99_queue_notifications_and_ignore_progress() {
        let mut terminal = TerminalCore::new(20, 2);

        // OSC 9;4;... is a progress bar, not a notification.
        terminal.feed(b"\x1b]9;4;1;50\x07");
        assert!(terminal.notification.is_empty());

        terminal.feed(b"\x1b]9;Build finished\x07");
        assert_eq!(terminal.notification, b"\0Build finished");

        terminal.feed(b"\x1b]777;notify;Cargo;All tests passed\x1b\\");
        assert_eq!(terminal.notification, b"Cargo\0All tests passed");

        terminal.feed(b"\x1b]99;;Task ready\x1b\\");
        assert_eq!(terminal.notification, b"\0Task ready");

        // RIS clears pending notification.
        terminal.feed(b"\x1bc");
        assert!(terminal.notification.is_empty());
    }

    #[test]
    fn answers_terminal_size_query() {
        let mut terminal = TerminalCore::new(80, 24);
        terminal.feed(b"\x1b[18t\x1b[19t");
        assert_eq!(terminal.response, b"\x1b[8;24;80t\x1b[8;24;80t");
    }

    #[test]
    fn private_csi_m_does_not_enable_underline() {
        let mut terminal = TerminalCore::new(16, 2);
        terminal.feed(b"\x1b[>4mChatCode");

        assert_eq!(terminal.cursor_style.attributes & ATTR_UNDERLINE, 0);
        for col in 0..8 {
            assert_eq!(
                terminal.cells[terminal.index(0, col)].attributes & ATTR_UNDERLINE,
                0,
                "column {col} unexpectedly has underline",
            );
        }
    }

    #[test]
    fn chatcode_keyboard_teardown_keeps_style_and_cursor_position() {
        let mut terminal = TerminalCore::new(32, 2);
        terminal.feed(b"prompt");
        terminal.feed(b"\x1b[>4m\x1b[<u\x1b[?2031l\x1b[?2004l");
        terminal.feed(b" clean");

        assert_eq!(terminal.row_text(0), "prompt clean");
        assert_eq!(terminal.cursor_style.attributes & ATTR_UNDERLINE, 0);
    }

    #[test]
    fn synchronized_output_mode_is_reported_and_reset() {
        let mut terminal = TerminalCore::new(16, 2);
        terminal.feed(b"\x1b[?2026hframe");
        assert_ne!(
            terminal.snapshot_metadata().mode_flags & MODE_SYNCHRONIZED_OUTPUT,
            0
        );
        terminal.feed(b"\x1b[?2026l");
        assert_eq!(
            terminal.snapshot_metadata().mode_flags & MODE_SYNCHRONIZED_OUTPUT,
            0
        );
    }

    #[test]
    fn supports_tab_set_clear_and_backward_tab() {
        let mut terminal = TerminalCore::new(16, 2);
        terminal.feed(b"\x1b[3g\x1b[5G\x1bH\x1b[1G\t");
        assert_eq!(terminal.cursor_col, 4);
        terminal.feed(b"\x1b[Z");
        assert_eq!(terminal.cursor_col, 0);
    }

    #[test]
    fn soft_and_hard_reset_restore_terminal_state() {
        let mut terminal = TerminalCore::new(8, 2);
        terminal.feed(b"\x1b[31m\x1b[?7l\x1b[1;2r\x1b[!p");
        assert!(terminal.auto_wrap);
        assert_eq!(terminal.margin_top, 0);
        assert_eq!(terminal.margin_bottom, 1);
        assert_eq!(terminal.cursor_style, CursorStyle::default());
        terminal.feed(b"\x1b[31mX\x1bc");
        assert_eq!(terminal.row_text(0), "");
        assert_eq!(terminal.cursor_style, CursorStyle::default());
        assert_eq!(terminal.scrollback_len, 0);
    }

    #[test]
    fn decsc_restores_style_and_1048_restores_position() {
        let mut terminal = TerminalCore::new(8, 3);
        terminal.feed(b"\x1b[31m\x1b7\x1b[32m\x1b8X");
        assert_eq!(
            terminal.cells[terminal.index(0, 0)].foreground,
            COLOR_NAMED | 1
        );
        terminal.feed(b"\x1b[2;3H\x1b[?1048h\x1b[1;1H\x1b[?1048lY");
        assert_eq!((terminal.cursor_row, terminal.cursor_col), (1, 3));
    }

    #[test]
    fn htop_mouse_modes_enable_press_and_release_reporting() {
        let mut terminal = TerminalCore::new(80, 25);
        terminal.feed(b"\x1b[?1006;1000h\x1b[?1016h");

        let snapshot = terminal.snapshot_metadata();
        assert_eq!(snapshot.mouse_mode, 2);
        assert_eq!(snapshot.mouse_report_mode, 2);
        assert!(terminal.mouse_pixel_mode);

        // Enabling 1016 alone must also activate SGR reporting mode.
        let mut pixel_only = TerminalCore::new(80, 25);
        pixel_only.feed(b"\x1b[?1000;1016h");
        assert_eq!(pixel_only.snapshot_metadata().mouse_report_mode, 2);
        assert!(pixel_only.mouse_pixel_mode);

        // RIS resets mouse tracking and pixel mode.
        pixel_only.feed(b"\x1bc");
        assert_eq!(pixel_only.snapshot_metadata().mouse_mode, 0);
        assert_eq!(pixel_only.snapshot_metadata().mouse_report_mode, 0);
        assert!(!pixel_only.mouse_pixel_mode);
    }

    #[test]
    fn answers_split_fish_dcs_and_background_queries() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.background_rgb = 0x123456;
        terminal.feed(b"\x1bP+q696e");
        terminal.feed(b"646e\x1b\\\x1b]11;?\x07");
        assert_eq!(
            terminal.response,
            b"\x1bP1+r696e646e=1b5b257031256453\x1b\\\x1b]11;rgb:1212/3434/5656\x07"
        );
    }

    #[test]
    fn answers_foreground_color_query_with_st_terminator() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.foreground_rgb = 0xaabbcc;
        terminal.feed(b"\x1b]10;?\x1b\\");
        assert_eq!(terminal.response, b"\x1b]10;rgb:aaaa/bbbb/cccc\x1b\\");
    }

    #[test]
    fn answers_da1_with_only_supported_baseline_capabilities() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1b[c");
        assert_eq!(terminal.response, b"\x1b[?1;2c");
    }

    #[test]
    fn cancelled_control_strings_resume_ground_state() {
        let mut terminal = TerminalCore::new(16, 2);
        terminal.feed(b"\x1b]2;discard\x18ok\x1bPdiscard\x1aok\x1b[12\x18yes");
        assert_eq!(terminal.row_text(0), "okokyes");
    }

    #[test]
    fn accepts_8_bit_c1_sequences() {
        let mut terminal = TerminalCore::new(16, 2);
        terminal.feed(b"\x9b2;3H X\x9d7;file:///tmp\x9c");
        assert_eq!((terminal.cursor_row, terminal.cursor_col), (1, 4));
        assert_eq!(terminal.working_directory.to_str().unwrap(), "file:///tmp");
    }

    #[test]
    fn utf8_continuation_bytes_are_not_c1_controls() {
        let mut terminal = TerminalCore::new(16, 2);
        // These UTF-8 scalars contain 0x9b, 0x90 and 0x9d continuation bytes.
        terminal.feed("ÛАÝ".as_bytes());
        assert_eq!(terminal.row_text(0), "ÛАÝ");
        assert_eq!(terminal.cursor_col, 3);
    }

    #[test]
    fn cjk_input_echo_survives_every_pty_chunk_boundary() {
        let text = "各体检机构体检项目详情";
        let mut terminal = TerminalCore::new(32, 2);

        // PTY reads may split anywhere, including after E5 in `各` and before
        // its 0x90 continuation byte. 0x90 is also the legacy 8-bit DCS byte,
        // but inside a pending UTF-8 scalar it is ordinary text data.
        for byte in text.as_bytes() {
            terminal.feed(std::slice::from_ref(byte));
        }

        assert_eq!(terminal.row_text(0), text);
        assert_eq!(terminal.cursor_col, text.chars().count() * 2);
    }

    #[test]
    fn utf8_output_cannot_swallow_codex_exit_cleanup() {
        let mut terminal = TerminalCore::new(32, 3);
        terminal.feed(b"shell\x1b[?1049h\x1b[?1004h\x1b[?2004h");
        assert!(terminal.using_alt);
        assert!(terminal.report_focus_mode);
        assert!(terminal.bracketed_paste_mode);

        // Each scalar contains a byte that is also an 8-bit C1 introducer.
        // They must remain part of UTF-8 instead of changing parser state and
        // swallowing the teardown emitted when Codex handles Ctrl-C.
        terminal.feed("ÛАÝ".as_bytes());
        terminal.feed(b"\x1b[?2004l\x1b[?1004l\x1b[?1049l prompt$ ");

        assert!(!terminal.using_alt);
        assert!(!terminal.report_focus_mode);
        assert!(!terminal.bracketed_paste_mode);
        assert_eq!(terminal.row_text(0), "shell prompt$");
    }

    #[test]
    fn keeps_logical_rows_ordered_after_screen_ring_wraps() {
        let mut terminal = TerminalCore::with_scrollback(2, 2, 8);
        terminal.feed(b"aa\r\nbb\r\ncc\r\ndd\r\nee");
        assert_eq!(terminal.row_text(0), "dd");
        assert_eq!(terminal.row_text(1), "ee");
        assert_eq!(terminal.scrollback_len, 3);
        assert_ne!(terminal.screen_head, 0);
    }

    #[test]
    fn top_anchored_partial_scroll_region_preserves_history() {
        let mut terminal = TerminalCore::with_scrollback(8, 5, 8);
        terminal.feed(b"old-one\r\nold-two");

        // Codex's standard history insertion strategy restricts scrolling to
        // the rows above its live viewport, then emits CRLF at the bottom of
        // that partial region. Those departed rows are native scrollback.
        terminal.feed(b"\x1b[1;3r\x1b[3;1H\r\nnew-one\r\nnew-two");

        assert_eq!(terminal.scrollback_len, 2);
        let first = terminal.scrollback_head * terminal.columns;
        let second =
            ((terminal.scrollback_head + 1) % terminal.max_scrollback_rows) * terminal.columns;
        let row_text = |row: &[TerminalCell]| {
            row.iter()
                .filter_map(|cell| match cell.codepoint {
                    0 => None,
                    value => char::from_u32(value),
                })
                .collect::<String>()
                .trim_end()
                .to_owned()
        };
        assert_eq!(
            row_text(&terminal.scrollback[first..first + terminal.columns]),
            "old-one"
        );
        assert_eq!(
            row_text(&terminal.scrollback[second..second + terminal.columns]),
            "old-two"
        );
        assert_eq!(terminal.row_text(1), "new-one");
        assert_eq!(terminal.row_text(2), "new-two");
    }

    #[test]
    fn supports_dec_special_graphics_and_origin_mode() {
        let mut terminal = TerminalCore::new(8, 4);
        terminal.feed(b"\x1b(0lqk\x1b(B\x1b[2;4r\x1b[?6hX");
        assert_eq!(terminal.row_text(0), "┌─┐");
        assert_eq!(terminal.row_text(1), "X");
        assert_eq!(terminal.cells[terminal.index(1, 0)].codepoint, 'X' as u32);
        assert_eq!(terminal.cells[terminal.index(0, 0)].codepoint, '┌' as u32);
    }

    #[test]
    fn respects_scroll_regions_and_line_edits() {
        let mut terminal = TerminalCore::new(8, 3);
        terminal.feed(b"one\r\ntwo\r\nthree");
        terminal.feed(b"\x1b[2;3r\x1b[3;1H\n");
        assert_eq!(terminal.row_text(0), "one");
        assert_eq!(terminal.row_text(1), "three");
        assert_eq!(terminal.row_text(2), "");

        terminal.feed(b"\x1b[2;1H\x1b[L");
        assert_eq!(terminal.row_text(1), "");
        assert_eq!(terminal.row_text(2), "three");
        terminal.feed(b"\x1b[M");
        assert_eq!(terminal.row_text(1), "three");
        assert_eq!(terminal.row_text(2), "");

        terminal.feed(b"\x1b[3;3r\x1b[3;1Hlast\x1b[L");
        assert_eq!(terminal.row_text(2), "");
    }

    #[test]
    fn parses_colon_sgr_truecolor_and_underline() {
        let mut terminal = TerminalCore::new(8, 2);
        terminal.feed(b"\x1b[38:2::255:128:0;4:3mX");
        let cell = terminal.cells[terminal.index(0, 0)];
        assert_eq!(cell.foreground, COLOR_RGB | 0xff8000);
        assert_ne!(cell.attributes & ATTR_UNDERLINE, 0);
        terminal.feed(b"\x1b[4:0mY");
        let next = terminal.cells[terminal.index(0, 1)];
        assert_eq!(next.attributes & ATTR_UNDERLINE, 0);
    }

    #[test]
    fn accepts_arbitrary_incremental_pty_bytes_without_panicking() {
        let mut terminal = TerminalCore::new(80, 24);
        let mut state = 0x9e37_79b9_u32;
        let mut bytes = [0_u8; 257];
        for round in 0..256 {
            for byte in &mut bytes {
                // Deterministic xorshift corpus: CI gets fuzz-like coverage
                // without depending on a random seed or external crate.
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                *byte = state as u8;
            }
            let split = (round * 37) % bytes.len();
            terminal.feed(&bytes[..split]);
            terminal.feed(&bytes[split..]);
            assert!(terminal.cursor_row < terminal.rows);
            assert!(terminal.cursor_col <= terminal.columns);
        }
    }
}

#[cfg(test)]
mod clipboard_tests {
    use super::*;

    fn clipboard(terminal: &mut TerminalCore) -> Vec<u8> {
        let mut destination = vec![0; MAX_STRING_BYTES];
        let length = unsafe {
            ssterm_terminal_take_clipboard(terminal, destination.as_mut_ptr(), destination.len())
        };
        destination.truncate(length);
        destination
    }

    #[test]
    fn osc52_writes_are_handed_to_the_host_once() {
        for stream in [
            "\x1b]52;c;aGVsbG8=\x07",
            "\x1b]52;;aGVsbG8=\x1b\\",
            "\x1b]52;s0;aGVsbG8=\x07",
        ] {
            let mut terminal = TerminalCore::new(10, 2);
            for byte in stream.bytes() {
                terminal.feed(&[byte]);
            }
            assert_eq!(clipboard(&mut terminal), b"aGVsbG8=", "{stream:?}");
            assert!(clipboard(&mut terminal).is_empty());
            assert!(terminal.response.is_empty());
        }
    }

    #[test]
    fn osc52_never_reads_clears_or_targets_the_primary_selection() {
        let mut terminal = TerminalCore::new(10, 2);
        terminal.feed(b"\x1b]52;c;?\x07\x1b]52;c;\x07\x1b]52;p;aGVsbG8=\x07");
        assert!(clipboard(&mut terminal).is_empty());
        assert!(terminal.response.is_empty());
    }

    #[test]
    fn osc52_longer_than_the_string_limit_is_dropped_whole() {
        let mut terminal = TerminalCore::new(10, 2);
        let stream = format!("\x1b]52;c;{}\x07", "QUFB".repeat(MAX_STRING_BYTES / 4));
        terminal.feed(stream.as_bytes());
        assert!(clipboard(&mut terminal).is_empty());
    }
}

#[cfg(test)]
mod alt_screen_resize_tests {
    use super::*;

    #[test]
    fn main_screen_reflows_after_resizing_inside_the_alternate_screen() {
        let mut terminal = TerminalCore::new(60, 10);
        terminal.feed(format!("{}\r\n", "x".repeat(50)).as_bytes());
        terminal.feed(b"\x1b[?1049h");
        terminal.feed(b"\x1b[1;1Hvim");
        terminal.resize(30, 10);
        assert_eq!(terminal.row_text(0), "vim");
        terminal.resize(60, 10);
        terminal.feed(b"\x1b[?1049l");
        assert!(!terminal.using_alt);
        assert_eq!(terminal.row_text(0), "x".repeat(50));
    }

    #[test]
    fn alt_screen_cursor_saves_do_not_clobber_the_main_screen_position() {
        // opencode (and other OpenTUI/Bubble Tea apps) save the cursor before
        // entering the alternate screen, then save/restore it again inside the
        // alternate screen. Each screen keeps its own DECSC slot in xterm and
        // iTerm2, so the inner saves must not replace the main-screen position
        // that `?1049l` restores.
        let mut terminal = TerminalCore::new(20, 10);
        terminal.feed(b"prompt$ \x1b[6;3H");
        terminal.feed(b"\x1b[s\x1b[?1049h\x1b[s\x1b[HALT\x1b[u");
        terminal.feed(b"\x1b[?1049l");
        assert!(!terminal.using_alt);
        assert_eq!(terminal.cursor_row, 5);
        assert_eq!(terminal.cursor_col, 2);
    }

    #[test]
    fn leaving_the_alt_screen_restores_the_main_screen_origin_mode() {
        let mut terminal = TerminalCore::new(10, 5);
        terminal.feed(b"\x1b[?1049h\x1b[?6h\x1b[?1049l");
        assert!(!terminal.origin_mode);

        let mut terminal = TerminalCore::new(10, 5);
        terminal.feed(b"\x1b[?6h\x1b[?1049h\x1b[?6l\x1b[?1049l");
        assert!(terminal.origin_mode);
    }

    #[test]
    fn entering_the_alt_screen_resets_leaked_keyboard_modes() {
        for enter in [&b"\x1b[?47h"[..], &b"\x1b[?1047h"[..], &b"\x1b[?1049h"[..]] {
            let mut terminal = TerminalCore::new(10, 5);
            terminal.feed(b"\x1b[?1h\x1b=");
            assert!(terminal.cursor_keys_mode && terminal.app_keypad_mode);
            terminal.feed(enter);
            assert!(!terminal.cursor_keys_mode, "{enter:?}");
            assert!(!terminal.app_keypad_mode, "{enter:?}");
        }
    }

    #[test]
    fn entering_the_alt_screen_discards_its_previous_saved_cursor() {
        let mut terminal = TerminalCore::new(10, 5);
        terminal.feed(b"\x1b[?1049h\x1b[3;3H\x1b[s\x1b[?1049l");
        terminal.feed(b"\x1b[?1049h\x1b[u");
        assert_eq!(terminal.cursor_row, 0);
        assert_eq!(terminal.cursor_col, 0);
    }

    #[test]
    fn reflow_never_splits_a_double_width_glyph_across_rows() {
        let mut terminal = TerminalCore::with_scrollback(6, 3, 8);
        terminal.feed("abc中".as_bytes());
        assert_eq!(terminal.row_text(0), "abc中");

        terminal.resize(4, 3);
        assert_eq!(terminal.row_text(0), "abc");
        assert_eq!(terminal.row_text(1), "中");
        assert_eq!(terminal.cells[4].width, 2);
        assert_eq!(terminal.cells[5].width, 0);

        terminal.resize(6, 3);
        assert_eq!(terminal.row_text(0), "abc中");
        assert_eq!(terminal.row_text(1), "");
    }

    #[test]
    fn cursor_follows_the_prompt_when_leaving_the_alternate_screen_at_a_new_size() {
        for (narrow, rows_after) in [(20, 10), (20, 6), (60, 5)] {
            let mut terminal = TerminalCore::new(60, 10);
            terminal.feed(format!("{}\r\nprompt$ ", "x".repeat(50)).as_bytes());
            terminal.feed(b"\x1b[?1049h\x1b[1;1Hvim");
            terminal.resize(narrow, rows_after);
            terminal.feed(b"\x1b[?1049l");
            assert_eq!(
                terminal.row_text(terminal.cursor_row).trim_end(),
                "prompt$",
                "narrow={narrow} rows={rows_after}"
            );
            assert_eq!(terminal.cursor_col, "prompt$ ".len());
        }
    }
}
