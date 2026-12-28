// TODOs
// - [ ] look into the builtin allocators
// - [ ] look into delete, free_all, and how to trace memory
// - [ ] unicode.is_control
// - [ ] better (+ more?) error handling
// - [ ] consider moving stuff out of main
// - [ ] maybe read about stuff
// - [ ] moar comments
// - [ ] look into or_else, or_return, or_break, or_continue, one-line if/else

package kilo

import "core:bytes"
import "core:fmt"
import "core:io"

// TODO: use #+build tag for debug for conditional import?
import "core:mem"

import "core:os"
import str "core:strings"
import "core:time"
import "core:unicode"

import "core:sys/linux"
import psx "core:sys/posix"

VERSION     :: "0.0.1"
WELCOME_MSG :: "Kilo editor -- version "

// Used for logging since printf-logging is unreliable now that
// we're working with the terminal itself
LOGS_FILENAME :: "logs"

TAB_STOP :: 8

// How many times to ask the user before quitting when there's unsaved
// changes to disk
QUIT_TIMES :: 3

// Escape sequences
// https://vt100.net/docs/vt100-ug/contents.html
// There's also core:terminal/ansi if you're into that
CLEAR_SCREEN               :: "\x1b[2J"
CLEAR_LINE_AFTER_CURSOR    :: "\x1b[K"
CURSOR_TOP_LEFT            :: "\x1b[H"
CURSOR_TO_COORDS           :: "\x1b[%d;%dH"
CURSOR_VISIBLE             :: "\x1b[?25h"
CURSOR_INVISIBLE           :: "\x1b[?25l"
INVERTED_COLORS            :: "\x1b[7m"
NORMAL_COLORS              :: "\x1b[m"

ESC            :: 0x1b
ENTER_KEY      :: '\r'
BACKSPACE      :: 127
ARROW_UP       :: 1000
ARROW_DOWN     :: 1001
ARROW_LEFT     :: 1002
ARROW_RIGHT    :: 1003
HOME_KEY       :: 1004
END_KEY        :: 1005
PAGE_UP        :: 1006
PAGE_DOWN      :: 1007
DEL_KEY        :: 1008

// In the terminal, pressing ctrl+key strips the upper 3 bits of the byte
// representation of the key, and sends that.
CTRL_F :: 'F' & 0x1f
CTRL_H :: 'H' & 0x1f
CTRL_L :: 'L' & 0x1f
CTRL_Q :: 'Q' & 0x1f
CTRL_S :: 'S' & 0x1f

// Sentinel value for the row index in case there was no match
NO_SEARCH_MATCH :: -1

Row :: struct {
	raw:    [dynamic]byte, // Holds the loaded text file
	render: [dynamic]byte, // Holds the representation of raw rendered on screen (mainly for tabs)
}

Search_Direction :: enum{Forwards, Backwards}

State :: struct {
	in_stream:          io.Stream,        // Stream to STDIN
	orig_term:          psx.termios,      // To remember original terminal state
	sb:                 str.Builder,      // To construct the string we print to the terminal
	status_msg:         [80]byte,         // To display messages to the user (e.g., for search)
	status_msg_len:     int,              // The length of the written status message (used for truncating)
	status_msg_time:    time.Tick,        // To hide the printed status message after a while
	file_rows:          [dynamic]Row,     // Holds the text of the loaded file
	filename:           string,           // Filename of the loaded file
	file_dirty:         bool,             // Whether the loaded file was modified
	quit_times:         int,              // If file dirty, the times the user has to quit before actually quitting
	n_screen_cols:      int,              // Available cols in the terminal
	n_screen_rows:      int,              // Available rows in the terminal
	file_row_offset:    int,              // The row of the file the user is currently scrolled to
	file_col_offset:    int,              // The col of the file the user is currently scrolled to
	cursor_x:           int,              // Where the cursor lies along the X axis (inside the file)
	cursor_y:           int,              // Where the cursor lies along the Y axis (inside the file)
	rcursor_x:          int,              // Where the cursor likes along the X axis (inside the file, as rendered)
	search_direction:   Search_Direction, // Whether to search forwards or backwards
	search_last_match_row_index:   int,              // Index to the row where the current match was found in
}

g_state: State

die :: proc(format: string, args: ..any) -> ! {
	// Clean everything up
	os.write_string(os.stdout, string(CLEAR_SCREEN + CURSOR_TOP_LEFT))
	// We're in raw mode, so we need to explicitly do \r\n,
	// because we've unset OPOST
	fmt.eprintf(format, ..args)
	fmt.eprint("\r\n")
	// We have to use psx.exit instead of, e.g., os.exit, to make sure that
	// the atexit we registered to disable the raw mode is not skipped.
	// TODO: Check if we can use defer instead
	psx.exit(1)
}

enable_raw_mode :: proc() {
	// Grab current terminal state
	if psx.tcgetattr(psx.STDIN_FILENO, &g_state.orig_term) != .OK {
		die("tcgetattr failure: %s", psx.strerror(psx.errno()))
	}
	// Make sure to cleanup
	psx.atexit(disable_raw_mode)
	raw := g_state.orig_term
	// Remove
	//  ICRNL:  so that carriage return ('\r') isn't translated to newline ('\n')
	//  IXON:   so that we disable software flow control (Ctrl+S/Ctrl+Q)
	//	 ECHO:   so that what we type into the terminal isn't printed on screen
	//  ICANON: so that we get each input byte separately instead of whole line at once
	//          (disable canonical mode)
	//  IEXTEN: so that Ctrl+V doesn't get special treatment
	//  ISIG:   so that INT, QUIT, SUSP, DSUSP (e.g., Ctrl+C/Ctrl+Z) don't generate signals
	//  OPOST:  so that newline ('\n') isn't translated to carriage return + newline ("\r\n")
	//          (disable output processing)
	//  BRKINT, INPCK, ISTRIP: more ancient stuff
	// Add
	//  CS8: so that character size is 8 bits per size (also ancient stuff)
	raw.c_cflag += {.CS8}
	raw.c_iflag -= {.BRKINT, .ICRNL,  .INPCK,  .ISTRIP, .IXON}
	raw.c_lflag -= {.ECHO,   .ICANON, .IEXTEN, .ISIG}
	raw.c_oflag -= {.OPOST}
	// Let's give the terminal read a timeout so it isn't indefinitely blocking.
	// We set VMIN to 0 so that there's no minimum number of characters
	// for a read,
	raw.c_cc[.VMIN] = 0
	// and VTIME so that read has a timeout of 0.1 seconds (VTIME is in deciseconds)
	raw.c_cc[.VTIME] = 1
	// TCSAFLUSH discards received, still not read, input, before applying the change,
	// so we don't leak any input after cleanup
	if psx.tcsetattr(psx.STDIN_FILENO, .TCSAFLUSH, &raw) != .OK {
		die("tcsetattr failure: %s", psx.strerror(psx.errno()))
	}
}

disable_raw_mode :: proc "c" () {
	psx.tcsetattr(psx.STDIN_FILENO, .TCSAFLUSH, &g_state.orig_term)
}

// Map the index of a char in row.raw (cursor_x) to the corresponding index
// in row.render (rcursor_x). Needed since row.render contains TAB_STOP spaces
// for each tab character in row.raw
cursor_x_to_rcursor_x :: proc(row: Row, cursor_x: int) -> (rcursor_x: int) {
	rcursor_x = 0
	// Loop through row.raw, up to cursor_x, calculating corresponding
	// rcursor_x as we go
	for idx in 0..<cursor_x {
		if row.raw[idx] == '\t' {
			rcursor_x += (TAB_STOP - 1) - (rcursor_x % TAB_STOP)
		}
		rcursor_x += 1
	}
	// In case the provided cursor_x was out of range
	return
}

// Map the index of a char in row.render (rcursor_x) to the corresponding
// index in row.raw (cursor_x). Needed since row.render contains TAB_STOP
// spaces for each tab character in row.raw
rcursor_x_to_cursor_x :: proc(row: Row, rcursor_x: int) -> (cursor_x: int) {
	current_rcursor_x := 0
	// Loop through row.raw, calculating corresponding rcursor_x
	// as we go,
	for ; cursor_x < len(row.raw); cursor_x += 1 {
		if row.raw[cursor_x] == '\t' {
			current_rcursor_x += (TAB_STOP - 1) - (current_rcursor_x % TAB_STOP)
		}
		current_rcursor_x += 1
		// and return when rcursor_x hits the given index
		if current_rcursor_x > rcursor_x {
			return
		}
	}
	// In case the provided rcursor_x was out of range
	return
}

update_row :: proc(r: ^Row) {
	clear(&r.render)
	for b in r.raw {
		if b == '\t' {
			append(&r.render, ' ')
			for len(r.render) % TAB_STOP != 0 {
				append(&r.render, ' ')
			}
		} else {
			append(&r.render, b)
		}
	}
}

insert_row :: proc(at: int, data: []byte) {
	if at < 0 || at > len(g_state.file_rows) {
		return
	}
	row: Row
	append(&row.raw, ..data)
	update_row(&row)
	inject_at(&g_state.file_rows, at, row)
	g_state.file_dirty = true
}

insert_newline :: proc() {
	// If we're at the beginning of a line,
	if g_state.cursor_x == 0 {
		// insert a blank line before the line we're on
		insert_row(g_state.cursor_y, nil)
	} else {
		// split the line into two rows
		current_row := &g_state.file_rows[g_state.cursor_y]
		insert_row(g_state.cursor_y + 1, current_row.raw[g_state.cursor_x:])
		// make sure the pointer is not invalidated by insert_row before resizing
		current_row = &g_state.file_rows[g_state.cursor_y]
		resize(&current_row.raw, g_state.cursor_x)
		update_row(current_row)
	}
	// Move the cursor to the beginning of the next row
	g_state.cursor_y += 1
	g_state.cursor_x = 0
}

// TODO: Move row append and inject to separate procs
// TODO: We need to check if we need to split in insert row, append row, etc.
// NOTE: make sure we also do g_state.file_dirty = true inside append row
insert_character :: proc(b: byte) {
	n_rows := len(g_state.file_rows)
	if g_state.cursor_y == n_rows {
		insert_row(n_rows, nil)
	}
	current_row := &g_state.file_rows[g_state.cursor_y]
	at := clamp(g_state.cursor_x, 0, len(current_row.raw))
	inject_at(&current_row.raw, at, b)
	update_row(current_row)
	g_state.cursor_x += 1
	g_state.file_dirty = true
}

// TODO: split to row_del_character and editor_del_character?
del_character :: proc() {
	// The cursor is after the end of the file, so there's nothing to delete
	if g_state.cursor_y >= len(g_state.file_rows) {
		return
	}
	// The cursor is at the beginning of the file, so there's nothing to delete
	if g_state.cursor_x == 0 && g_state.cursor_y == 0 {
		return
	}

	current_row := &g_state.file_rows[g_state.cursor_y]
	// If the cursor is not at the beginning of the line,
	if g_state.cursor_x > 0 {
		// we want to delete the character one left to the cursor
		at := g_state.cursor_x - 1
		if at >= len(current_row.raw) {
			return
		}
		ordered_remove(&current_row.raw, at)
		update_row(current_row)
		g_state.cursor_x -= 1
		g_state.file_dirty = true
	} else {
		// we have to effectively append this row to the previous one
		// in place of the previous row's newline
		previous_row := &g_state.file_rows[g_state.cursor_y - 1]
		// Move the cursor all the way to the end of the previous row
		g_state.cursor_x = len(previous_row.raw)
		// TODO: Check if this is efficient enough, or whether we can do it
		// some other way (i.e., is this implemented with memcopy under the hood?)
		// First, append the current row to the previous row,
		append(&previous_row.raw, ..current_row.raw[:])
		update_row(previous_row)
		// And then, remove the current row
		delete(current_row.raw)
		delete(current_row.render)
		ordered_remove(&g_state.file_rows, g_state.cursor_y)
		g_state.cursor_y -= 1
		g_state.file_dirty = true
	}
}

open_file :: proc(filename: string) {
	data, err := os.read_entire_file(filename, context.allocator)
	if err != nil {
		die("read_entire_file failure: %v", err)
	}
	defer delete(data)
	it := data
	for line in bytes.split_iterator(&it, {'\n'}) {
		insert_row(len(g_state.file_rows), bytes.trim_right(line, {'\r'}))
	}
	delete(g_state.filename)
	g_state.filename = str.clone(filename)
	g_state.file_dirty = false
}

write_file :: proc(filename: string, data: []byte) -> (err: os.Error) {
	// File permissions: 0644
	// Permissions_Read_All is Read_User + Read_Group + Read_Other
	perms := os.Permissions_Read_All + {.Write_User}
	f := os.open(filename, os.File_Flags{.Create, .Write}, perms) or_return
	defer os.close(f)
	os.truncate(f, i64(len(data))) or_return
	os.write(f, data) or_return
	return
}

// Save modified, already-loaded file on disk (see open_file)
save_file :: proc() -> (ok: bool) {
	if g_state.filename == "" {
		ret: bool
		g_state.filename, ret = prompt("Save as: %s", nil)
		if !ret {
			set_status_msg("Save aborted")
			return
		}
	}
	
	buf: [dynamic]byte
	defer delete(buf)
	for row in g_state.file_rows {
		append(&buf, ..row.raw[:])
		append(&buf, '\n')
	}
	// TODO: We should write to a copy first, and only if everything is
	// okay replace the original with the copy, otherwise delete the copy
	// and let the user know through the message line or something
	if err := write_file(g_state.filename, buf[:]); err != nil {
		set_status_msg("Can't save! I/O error: %v", err)
		return
	} else {
		set_status_msg("%d bytes written to disk", len(buf))
		g_state.file_dirty = false
		return true
	}
}

find_callback :: proc(query: string, key: int) {
	if key == ENTER_KEY || key == ESC {
		// Reset the search state to its defaults
		g_state.search_direction = .Forwards
		g_state.search_last_match_row_index = NO_SEARCH_MATCH
		return
	} else if key == ARROW_RIGHT || key == ARROW_DOWN {
		g_state.search_direction = .Forwards
	} else if key == ARROW_LEFT || key == ARROW_UP {
		g_state.search_direction = .Backwards
	} else {
		// Reset the search state to its defaults
		g_state.search_direction = .Forwards
		g_state.search_last_match_row_index = NO_SEARCH_MATCH
	}

	// If there wasn't a last match, we search forwards for the next match
	if g_state.search_last_match_row_index == NO_SEARCH_MATCH {
		g_state.search_direction = .Forwards
	}

	// Search the loaded file contents for the query
	b_query := transmute([]byte)query
	current_match_index := g_state.search_last_match_row_index
	current_row: Row
	for _ in g_state.file_rows {
		// Update the current row index according to the search direction
		if g_state.search_direction == .Forwards {
			current_match_index += 1
		} else {
			current_match_index -= 1
		}

		// Make sure the current index isn't out of bounds
		current_match_index = clamp(current_match_index, 0, len(g_state.file_rows) - 1)

		current_row = g_state.file_rows[current_match_index]
		// Search the current row for the query
		at := bytes.index(current_row.render[:], b_query)
		// If there was a match,
		if at >= 0 {
			// Update the last match row index
			g_state.search_last_match_row_index = current_match_index
			// Place the cursor at the start of the match
			g_state.cursor_y = current_match_index
			g_state.cursor_x = rcursor_x_to_cursor_x(current_row, at)
			// Set row offset so that we're scrolled all the way to the bottom of the file,
			// so that `scroll` will scroll upwards at the next screen refresh, and the
			// matching line will be at the top of the screen. That way, the user doesn't
			// have to go looking for the matching line
			g_state.file_row_offset = len(g_state.file_rows)
			break
		}
	}
}

find :: proc() {
	// Save cursor position to restore after search
	saved_cx := g_state.cursor_x
	saved_cy := g_state.cursor_y
	saved_coloff := g_state.file_col_offset
	saved_rowoff := g_state.file_row_offset

	_, ok := prompt("Search: %s (Use ESC/Arrows/Enter)", find_callback)
	// Restore cursor position if user aborted search
	if !ok {
		g_state.cursor_x = saved_cx
		g_state.cursor_y = saved_cy
		g_state.file_col_offset = saved_coloff
		g_state.file_row_offset = saved_rowoff
	}
}

init :: proc() {
	g_state.in_stream = os.to_stream(os.stdin)

	// We should just be able to call get_terminal_size(), which is merged upstream
	// but not yet in an Odin release:
	// w, h, ok := terminal.get_terminal_size()

	// Here's the linux version (core/terminal/terminal_linux.odin):
	Winsize :: struct {
		row, col, xpixel, ypixel: u16,
	}
	ws: Winsize
	// We could also use "\x1b[999C\x1b[999B" to reposition the cursor to the bottom
	// right corner of the screen, and manually calculate the number of cols and rows,
	// if the device doesn't support ioctl, but eh.
	ret := int(linux.ioctl(psx.STDOUT_FILENO, linux.TIOCGWINSZ, uintptr(&ws)))
	// ioctl returns errno negated
	if ret < 0 {
		die("ioctl failure: %v", linux.Errno(-ret))
	}
	w := int(ws.col)
	h := int(ws.row)
	if w <= 0 || h <= 0 {
		die("Terminal reported zero window size")
	}
	g_state.n_screen_cols, g_state.n_screen_rows = w, h

	// Second-to-last row is reserved for the statusline.
	// Last row (bottom of the screen) is reserved for the status message
	g_state.n_screen_rows -= 2

	g_state.sb = str.builder_make()

	// Used for making sure the user doesn't accidentally close the editor
	// while there are unsaved changes in the loaded file. If so, we ask the user
	// to quit multiple times before finally letting them quit
	g_state.quit_times = QUIT_TIMES

	g_state.search_last_match_row_index = NO_SEARCH_MATCH
}

// We don't use this in release builds, since the OS can just reclaim
// all leaked memory on exit. We just use this in debug builds so that
// these allocations don't hide actual leak problems
de_init :: proc() {
	for row in g_state.file_rows {
		delete(row.raw)
		delete(row.render)
	}
	delete(g_state.file_rows)
	delete(g_state.filename)
	str.builder_destroy(&g_state.sb)
}

// TODO: Use Odin loggers?
log :: proc(format: string, args: ..any) -> (ok: bool) {
	f, err := os.open(LOGS_FILENAME, os.File_Flags{.Append, .Create, .Write})
	if err != nil {
		return
	}
	defer os.close(f)
	fmt.fprintfln(f, format, ..args)
	return true
}

// Adapted from core/unicode/letter.odin.
// We could also use iscntrl from libc, or unicode.is_control(rune(x))
is_control :: proc(b: byte) -> bool #no_bounds_check {
	pC :: 1<<0 // a control character
	return unicode.char_properties[b] & pC != 0
}

// This is meant to be called after we got an escape from the user.
// read_byte errors when there's no data to read (EOF).
// We don't treat EOF as an error, since we've set
// VMIN to 0 and VTIME to 1 in enable_raw_mode.
// We don't know whether the user just wanted to press escape, or
// start inputting an escape sequence. We convert .EOF to nil, as
// it just means the escape sequence has ended. Use read_sequence
// so that outer callers don't have to also check for .EOF
read_sequence :: proc() -> (b: byte, ok: bool, err: io.Error) {
	b, err = io.read_byte(g_state.in_stream)
	if err == .EOF {
		// Sequence ended
		err = nil
		return
	}
	ok = err == nil
	return
}

read_key :: proc() -> (key: int, err: os.Error) {
	c: byte
	// read_byte errors when there's no data to read (EOF).
	// We don't treat EOF as an error, since we've set
	// VMIN to 0 and VTIME to 1 in enable_raw_mode
	for c, err = io.read_byte(g_state.in_stream); err == .EOF; {
		c, err = io.read_byte(g_state.in_stream)
	}
	// If there was an actual read_byte error, early return
	if err != nil {
		return
	}

	// If we got an escape sequence, there could be more bytes ahead
	// that we should interpret as a single key. We attempt to do just
	// that. However, now, if we get an .EOF, it doesn't really make sense
	// to re-read, so we use read_sequence to treat .EOF as nil.
	// That allows read_key callers to just do if err != nil, instead of
	// also checking for .EOF
	if c == ESC {
		// If we fail to decode, default to ESC which gets ignored
		// by the editor
		key = ESC
		seq0, ok0 := read_sequence() or_return
		if !ok0 {
			return
		}
		seq1, ok1 := read_sequence() or_return
		if !ok1 {
			return
		}
		if seq0 == '[' {
			if seq1 >= '0' && seq1 <= '9' {
				seq2, ok2 := read_sequence() or_return
				if !ok2 {
					return
				}
				if seq2 == '~' {
					switch seq1 {
					case '1': key = HOME_KEY
					case '3': key = DEL_KEY
					case '4': key = END_KEY
					case '5': key = PAGE_UP
					case '6': key = PAGE_DOWN
					case '7': key = HOME_KEY
					case '8': key = END_KEY
					}
				}
			} else
			{
				switch seq1 {
				case 'A': key = ARROW_UP
				case 'B': key = ARROW_DOWN
				case 'C': key = ARROW_RIGHT
				case 'D': key = ARROW_LEFT
				case 'H': key = HOME_KEY
				case 'F': key = END_KEY
				}
			}
		} else if seq0 == 'O' {
			switch seq1 {
			case 'H': key = HOME_KEY
			case 'F': key = END_KEY
			}
		}
	} else {
		key = int(c)
	}
	return
}

move_cursor :: proc(key: int) {
	assert(g_state.cursor_x >= 0)
	assert(g_state.cursor_y >= 0)

	switch key {
	case ARROW_LEFT:
		if g_state.cursor_x != 0 {
			g_state.cursor_x -= 1
		// If already at the leftmost of the line, and there's another line above,
		} else if g_state.cursor_y > 0 {
			// move all the way to the end of the previous line
			g_state.cursor_y -= 1
			g_state.cursor_x = len(g_state.file_rows[g_state.cursor_y].raw)
		}
	case ARROW_DOWN:
		if g_state.cursor_y < len(g_state.file_rows) {
			g_state.cursor_y += 1
		}
	case ARROW_UP:
		if g_state.cursor_y > 0 {
			g_state.cursor_y -= 1
		}
	case ARROW_RIGHT:
		if g_state.cursor_y < len(g_state.file_rows) {
			current_row := g_state.file_rows[g_state.cursor_y]
			// We allow cursor_x to be one past the end of the row,
			// so that the user can append text
			if g_state.cursor_x < len(current_row.raw) {
				g_state.cursor_x += 1
			// If already at the rightmost of the line, and there's another line below,
			} else if g_state.cursor_x == len(current_row.raw) {
				// move all the way to the start of the next line
				g_state.cursor_y += 1
				g_state.cursor_x = 0
			}
		}
	}

	// Snap cursor to the end of the line, if it's after the end
	// (e.g., when scrolling down from a larger line to a smaller line)
	if g_state.cursor_y < len(g_state.file_rows) {
		current_row := g_state.file_rows[g_state.cursor_y]
		g_state.cursor_x = min(g_state.cursor_x, len(current_row.raw))
	} else {
		g_state.cursor_x = 0
	}
}

process_keypress :: proc() -> (should_quit: bool) {
	b, err := read_key()
	if err != nil {
		die("read_key failure")
	}
	switch b {
	case ENTER_KEY: insert_newline()
	case CTRL_Q:
		{
			if g_state.file_dirty && g_state.quit_times > 0 {
				name := g_state.filename if g_state.filename != "" else "[No Name]"
				// Truncate long filenames
				name = name[:min(len(name), 20)]
				set_status_msg("%s has unsaved changes. Press Ctrl-Q %d more times to quit",
					name, g_state.quit_times)
				g_state.quit_times -= 1
				// Early return here so that we don't reset quit_times after the
				// switch is done
				return
			}
			// Quit for real
			should_quit = true
			return
		}
	case CTRL_S:                                           save_file()
	case ARROW_LEFT, ARROW_DOWN, ARROW_UP, ARROW_RIGHT:    move_cursor(b)
	case HOME_KEY:                                         g_state.cursor_x = 0
	case END_KEY:
		{
			if g_state.cursor_y < len(g_state.file_rows) {
				current_row := g_state.file_rows[g_state.cursor_y]
				g_state.cursor_x = len(current_row.raw)
			}
		}
	case CTRL_F: find()
	// Ctrl+H sends 8, which is the code backspace would send back in the day.
	// We handle it as well, because why not
	case BACKSPACE, CTRL_H: del_character()
	case DEL_KEY:
		{
			move_cursor(ARROW_RIGHT)
			del_character()
		}
	case PAGE_UP:
		{
			g_state.cursor_y = g_state.file_row_offset
			for _ in 0..<g_state.n_screen_rows {
				move_cursor(ARROW_UP)
			}
		}
	case PAGE_DOWN:
		{
			g_state.cursor_y = g_state.file_row_offset + g_state.n_screen_rows - 1
			if g_state.cursor_y > len(g_state.file_rows) {
				g_state.cursor_y = len(g_state.file_rows)
			}
			for _ in 0..<g_state.n_screen_rows {
				move_cursor(ARROW_DOWN)
			}
		}
	case CTRL_L:
	case ESC:
	// If it's any other character, insert in the text.
	// By this point, it should be a "normal" character, like a letter
	case: insert_character(byte(b))
	}

	g_state.quit_times = QUIT_TIMES
	return
}

scroll :: proc() {
	g_state.rcursor_x = 0
	if g_state.cursor_y < len(g_state.file_rows) {
		current_row := g_state.file_rows[g_state.cursor_y]
		g_state.rcursor_x = cursor_x_to_rcursor_x(current_row, g_state.cursor_x)
	}
	g_state.file_row_offset = min(g_state.file_row_offset, g_state.cursor_y)
	// If the cursor is below the visible window, scroll down to the cursor
	if g_state.cursor_y >= g_state.file_row_offset + g_state.n_screen_rows {
		g_state.file_row_offset = g_state.cursor_y - g_state.n_screen_rows + 1
	}
	g_state.file_col_offset = min(g_state.file_col_offset, g_state.rcursor_x)
	// If the cursor is right to the visible window, scroll right to the cursor
	if g_state.rcursor_x >= g_state.file_col_offset + g_state.n_screen_cols {
		g_state.file_col_offset = g_state.rcursor_x - g_state.n_screen_cols + 1
	}
}

draw_rows :: proc(sb: ^str.Builder) {
	for row in 0..<g_state.n_screen_rows {
		file_row := row + g_state.file_row_offset
		if file_row >= len(g_state.file_rows) {
			if row == g_state.n_screen_rows / 3 && len(g_state.file_rows) == 0 {
				msg := WELCOME_MSG + VERSION
				msg_len := len(msg)
				// Center welcome message
				pad := (g_state.n_screen_cols - msg_len) / 2
				if pad > 0 {
					str.write_byte(sb, '~')
					for _ in 1..<pad {
						str.write_byte(sb, ' ')
					}
				}
				// Truncate welcome message if not enough cols
				str.write_string(sb, msg[:min(len(msg), g_state.n_screen_cols)])
			} else {
				str.write_byte(sb, '~')
			}
		} else {
			row := &g_state.file_rows[file_row]
			start := min(g_state.file_col_offset, len(row.render))
			end := min(start + g_state.n_screen_cols, len(row.render))
			str.write_string(sb, string(row.render[start:end]))
		}
		str.write_string(sb, CLEAR_LINE_AFTER_CURSOR)
		str.write_string(sb, "\r\n")
	}
}

draw_status_line :: proc(sb: ^str.Builder) {
	str.write_string(sb, INVERTED_COLORS)

	name := g_state.filename if g_state.filename != "" else "[No Name]"
	// Truncate long filenames
	name = name[:min(len(name), 20)]
	
	modified := " (modified)" if g_state.file_dirty else ""

	n_rows := len(g_state.file_rows)
	sbuf, rbuf: [80]byte
	status: string
	if n_rows > 0 {
		status = fmt.bprintf(sbuf[:], "%v - %v lines%v", name, n_rows, modified)
	} else {
		status = fmt.bprintf(sbuf[:], "%v", name)
	}

	n := min(len(status), g_state.n_screen_cols)
	str.write_string(sb, status[:n])

	rstatus := fmt.bprintf(rbuf[:], "%v/%v", g_state.cursor_y + 1, len(g_state.file_rows))
	gap := g_state.n_screen_cols - n
	show_right := gap >= len(rstatus) && n_rows > 0
	if show_right {
		gap -= len(rstatus)
	}

	for _ in 0..<gap {
		str.write_byte(sb, ' ')
	}
	if show_right {
		str.write_string(sb, rstatus)
	}
	str.write_string(sb, NORMAL_COLORS)
	// 1 line to make room for the status message
	str.write_string(sb, "\r\n")
}

draw_message_line :: proc(sb: ^str.Builder) {
	str.write_string(sb, CLEAR_LINE_AFTER_CURSOR)
	msg_len := g_state.status_msg_len
	if msg_len > 0 {
		n := min(msg_len, g_state.n_screen_cols)
		elapsed := time.tick_diff(g_state.status_msg_time, time.tick_now())
		if time.duration_seconds(elapsed) < 5 {
			str.write_bytes(sb, g_state.status_msg[:n])
		}
	}
}

refresh_screen :: proc() {
	str.builder_reset(&g_state.sb)

	scroll()

	str.write_string(&g_state.sb, CURSOR_INVISIBLE)
	str.write_string(&g_state.sb, CURSOR_TOP_LEFT)

	draw_rows(&g_state.sb)
	draw_status_line(&g_state.sb)
	draw_message_line(&g_state.sb)

	// cursor_x/cursor_y are 0-indexed, so we +1
	fmt.sbprintf(&g_state.sb, CURSOR_TO_COORDS,
	             // cursor_y is where the cursor is in the file, we subtract file_row_offset
					 // to know where the cursor lies in the screen
					 (g_state.cursor_y - g_state.file_row_offset) + 1,
					 (g_state.rcursor_x - g_state.file_col_offset) + 1)
	str.write_string(&g_state.sb, CURSOR_VISIBLE)
	// TODO: Error handling
	os.write(os.stdout, g_state.sb.buf[:])
}

set_status_msg :: proc(format: string, args: ..any) {
	g_state.status_msg_len = len(fmt.bprintf(g_state.status_msg[:], format, ..args))
	g_state.status_msg_time = time.tick_now()
}

prompt_callback :: proc(query: string, key: int)
prompt :: proc(prompt: string, callback: prompt_callback) -> (input: string, ok: bool) {
	sb := str.builder_make()
	defer if !ok {
		str.builder_destroy(&sb)
	}
	for {
		set_status_msg(prompt, str.to_string(sb))
		refresh_screen()
		key, err := read_key()
		if err != nil {
			return
		}
		switch key {
		case DEL_KEY, CTRL_H, BACKSPACE:
			{
				str.pop_byte(&sb)
			}
		case ESC:
			{
				set_status_msg("")
				if callback != nil {
					callback(str.to_string(sb), key)
				}
				return
			}
		case ENTER_KEY:
			{
				if str.builder_len(sb) > 0 {
					set_status_msg("")
					if callback != nil {
						callback(str.to_string(sb), key)
					}
					return str.to_string(sb), true
				}
			}
		case:
			if key < 128 && !is_control(byte(key)) {
				str.write_byte(&sb, byte(key))
			}
		}

		if callback != nil {
			callback(str.to_string(sb), key)
		}
	}
}

_main :: proc() {
	enable_raw_mode()
	init()
	if len(os.args) > 1 {
		open_file(os.args[1])
	}

	set_status_msg("HELP: Ctrl-S = save | Ctrl-Q = quit | Ctrl-F = find")

	for {
		refresh_screen()
		if should_quit := process_keypress(); should_quit {
			// Clean everything up
			os.write_string(os.stdout, string(CLEAR_SCREEN + CURSOR_TOP_LEFT))
			return
		}
	}
}

main :: proc() {
	when ODIN_DEBUG {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		context.allocator = mem.tracking_allocator(&track)

		defer {
			de_init()
			if len(track.allocation_map) > 0 {
				log("=== %v allocations not freed: ===", len(track.allocation_map))
				for _, entry in track.allocation_map {
					log("- %v bytes @ %v", entry.size, entry.location)
				}
			}
			mem.tracking_allocator_destroy(&track)
		}
	}

	_main()
}

