#ifndef SSTERM_TERMINAL_CORE_H
#define SSTERM_TERMINAL_CORE_H

#include <stddef.h>
#include <stdint.h>

typedef struct SstermTerminalCore SstermTerminalCore;

typedef struct {
  uint32_t dirty_row_start;
  uint32_t dirty_row_end;
  uint32_t cursor_col;
  uint32_t cursor_row;
  uint32_t bell_count;
  uint32_t title_changed;
  uint32_t working_directory_changed;
} SstermTerminalUpdate;

// A scalar cell for renderer/parity consumers. `codepoint == 0` denotes an
// unpainted cell (including the trailing half of a double-width scalar).
typedef struct {
  uint32_t codepoint;
  uint32_t foreground;
  uint32_t background;
  uint32_t attributes;
  uint32_t underline_color;
  uint8_t width;
  uint8_t reserved[3];
} SstermTerminalCell;

typedef struct {
  uint32_t columns;
  uint32_t rows;
  uint32_t scrollback_rows;
  uint32_t cursor_col;
  uint32_t cursor_row;
  uint32_t using_alternate_screen;
  uint32_t mode_flags;
  uint32_t mouse_mode;
  uint32_t mouse_report_mode;
  uint32_t cursor_shape;
  uint64_t generation;
  uint64_t scrollback_sequence;
  uint64_t history_epoch;
} SstermTerminalSnapshot;

SstermTerminalCore *ssterm_terminal_create(uint32_t columns, uint32_t rows);
SstermTerminalCore *ssterm_terminal_create_with_scrollback(
    uint32_t columns, uint32_t rows, uint32_t max_scrollback_rows);
void ssterm_terminal_destroy(SstermTerminalCore *terminal);
SstermTerminalUpdate ssterm_terminal_feed(
    SstermTerminalCore *terminal, const uint8_t *bytes, size_t length);
void ssterm_terminal_resize(
    SstermTerminalCore *terminal, uint32_t columns, uint32_t rows);
void ssterm_terminal_set_background_rgb(
    SstermTerminalCore *terminal, uint32_t rgb);

// Copies and consumes pending terminal query responses. Returns the required
// byte count without consuming when the destination is null or too small.
size_t ssterm_terminal_take_response(
    SstermTerminalCore *terminal, uint8_t *destination,
    size_t destination_capacity);

// Hands over the base64 text of the latest OSC 52 clipboard write, if any.
// Returns the bytes required, copying and forgetting them only when
// `destination` is large enough. Clipboard queries are ignored.
size_t ssterm_terminal_take_clipboard(
    SstermTerminalCore *terminal, uint8_t *destination,
    size_t destination_capacity);

// Pending desktop notification from OSC 9 / 777 / 99, encoded as UTF-8
// `title\0body`. Reading with sufficient capacity consumes it.
size_t ssterm_terminal_take_notification(
    SstermTerminalCore *terminal, uint8_t *destination,
    size_t destination_capacity);

// Writes a UTF-8 rendering of one row, without trailing blank cells. The
// returned value is the bytes required excluding the NUL terminator. If the
// destination is null or too small, no partial UTF-8 sequence is written.
size_t ssterm_terminal_row_text(
    const SstermTerminalCore *terminal, uint32_t row, char *destination,
    size_t destination_length);
SstermTerminalCell ssterm_terminal_cell(
    const SstermTerminalCore *terminal, uint32_t row, uint32_t column);

// Copies the complete visible grid into caller-owned storage and returns the
// required number of cells. If `destination_capacity` is too small, metadata
// is still written but the destination is left untouched. Callers are expected
// to retain and reuse their allocation between frames.
size_t ssterm_terminal_snapshot(
    const SstermTerminalCore *terminal,
    SstermTerminalSnapshot *metadata,
    SstermTerminalCell *destination,
    size_t destination_capacity);

// Renderer fast path. Each cell is written as five uint32 words matching the
// vendored xterm BufferLine layout: foreground, background, attributes,
// encoded content (codepoint | width << 22), and underline color.
size_t ssterm_terminal_snapshot_xterm_cells(
    const SstermTerminalCore *terminal,
    SstermTerminalSnapshot *metadata,
    uint32_t *destination,
    size_t destination_word_capacity);
// Retains a complete snapshot but packs only changed rows. Revisions are
// caller-owned, initialized to zero, and retained with metadata/destination.
// Each consumer must have its own revision array. A capacity probe updates
// metadata but leaves cells/revisions untouched. Retry with force_full = 1
// after growing storage; also force a rebuild when replacing destination data.
size_t ssterm_terminal_snapshot_xterm_cells_incremental(
    const SstermTerminalCore *terminal,
    SstermTerminalSnapshot *metadata,
    uint32_t *destination, size_t destination_word_capacity,
    uint64_t *row_revisions, size_t revision_capacity, uint32_t force_full);
// Copies a chronological slice of retained main-screen history in the same
// packed layout. `start_row` is relative to the oldest retained row.
size_t ssterm_terminal_history_xterm_cells(
    const SstermTerminalCore *terminal, uint32_t start_row,
    uint32_t row_count, uint32_t *destination,
    size_t destination_word_capacity);
uint32_t ssterm_terminal_scrollback_rows(const SstermTerminalCore *terminal);
const char *ssterm_terminal_title(const SstermTerminalCore *terminal);
const char *ssterm_terminal_working_directory(const SstermTerminalCore *terminal);

// OSC 8 hyperlink table. Ids are one-based and contiguous; old tables are
// discarded on RIS, which bumps the epoch so callers clear their cache and
// refetch from one even if the new count matches the old count.
uint32_t ssterm_terminal_hyperlink_count(
    const SstermTerminalCore *terminal);
uint64_t ssterm_terminal_hyperlink_epoch(
    const SstermTerminalCore *terminal);
size_t ssterm_terminal_hyperlink(
    const SstermTerminalCore *terminal, uint32_t id, char *destination,
    size_t destination_capacity);

// Grapheme cluster side-table for combining marks, variation selectors, and
// ZWJ sequences. Cells with bit 21 set in codepoint reference a 1-based id.
uint32_t ssterm_terminal_grapheme_count(const SstermTerminalCore *terminal);
uint64_t ssterm_terminal_grapheme_epoch(const SstermTerminalCore *terminal);
size_t ssterm_terminal_grapheme(
    const SstermTerminalCore *terminal, uint32_t id, char *destination,
    size_t destination_capacity);

// Keyboard protocol state parsed from the PTY stream. The Dart input layer
// uses these to encode modified keys for xterm modifyOtherKeys and Kitty's
// progressive keyboard protocol.
uint32_t ssterm_terminal_kitty_keyboard_flags(
    const SstermTerminalCore *terminal);
uint32_t ssterm_terminal_modify_other_keys(
    const SstermTerminalCore *terminal);
uint32_t ssterm_terminal_mouse_pixel_mode(
    const SstermTerminalCore *terminal);

typedef struct SstermShellCommandMark {
  int64_t prompt_row;
  int64_t command_row;
  int64_t output_row;
  int64_t end_row;
  int32_t exit_code;
  uint32_t has_exit_code;
} SstermShellCommandMark;

// OSC 133 / 633 semantic shell command marks. Rows are relative to the start
// of the current retained buffer (scrollback + screen), or -1 if unset.
uint64_t ssterm_terminal_shell_marks_epoch(const SstermTerminalCore *terminal);
size_t ssterm_terminal_shell_marks(
    const SstermTerminalCore *terminal, SstermShellCommandMark *destination,
    size_t capacity);

// Dynamic color overrides from OSC 4/10/11/12. Epoch changes when the
// overrides change; 259 words are palette[256], foreground, background and
// cursor, with UINT32_MAX meaning "use the theme value".
uint64_t ssterm_terminal_color_epoch(const SstermTerminalCore *terminal);
size_t ssterm_terminal_color_overrides(
    const SstermTerminalCore *terminal, uint32_t *destination,
    size_t destination_capacity);

#endif
