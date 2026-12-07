// TODOs
// - [ ] look into the builtin allocators
// - [ ] look into delete, free_all, and how to trace memory
// - [ ] unicode.is_control
// - [ ] better (+ more?) error handling
// - [ ] consider moving stuff out of main
// - [ ] maybe read about stuff
// - [ ] moar comments

package kilo

import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import str "core:strings"
import "core:time"
import "core:unicode"

import "core:sys/linux"
import psx "core:sys/posix"

VERSION :: "0.0.1"
WELCOME_MSG :: "Kilo editor -- version "

TAB_STOP :: 8

// Escape sequences
// https://vt100.net/docs/vt100-ug/contents.html
// There's also core:terminal/ansi if you're into that
CLEAR_SCREEN :: "\x1b[2J"
CLEAR_LINE_AFTER_CURSOR :: "\x1b[K"
CURSOR_TOP_LEFT :: "\x1b[H"
CURSOR_TO_COORDS :: "\x1b[%d;%dH"
CURSOR_VISIBLE :: "\x1b[?25h"
CURSOR_INVISIBLE :: "\x1b[?25l"
// https://vt100.net/docs/vt100-ug/chapter3.html#SGR
INVERTED_COLORS :: "\x1b[7m"
NORMAL_COLORS :: "\x1b[m"

ESC :: 0x1b
ARROW_UP :: 1000
ARROW_DOWN :: 1001
ARROW_LEFT :: 1002
ARROW_RIGHT :: 1003
HOME_KEY :: 1004
END_KEY :: 1005
PAGE_UP :: 1006
PAGE_DOWN :: 1007
DEL_KEY :: 1008

// In the terminal, pressing ctrl+key strips the upper 3 bits of the byte
// representation of the key, and sends that.
CTRL_Q :: 'Q' & 0x1f

Row :: struct {
	raw:    [dynamic]byte, // Holds the loaded text file
	render: [dynamic]byte, // Holds the representation of raw rendered on screen (mainly for tabs)
}

State :: struct {
	in_stream:       io.Stream, // Stream to STDIN
	orig_term:       psx.termios, // To remember original terminal state
	sb:              str.Builder, // To construct the string we print to the terminal
	status_msg:      [80]byte, // To display messages to the user (e.g., for search)
	status_msg_len:  int, // The length of the written status message (used for truncating)
	status_msg_time: time.Tick, // To hide the printed status message after a while
	file_rows:       [dynamic]Row, // Holds the text of the loaded file
	filename:        string, // Filename of the loaded file
	logs_filename:   string, // Filename to store logs
	n_screen_cols:   int, // Available cols in the terminal
	n_screen_rows:   int, // Available rows in the terminal
	file_row_offset: int, // The row of the file the user is currently scrolled to
	file_col_offset: int, // The col of the file the user is currently scrolled to
	cursor_x:        int, // Where the cursor lies along the X axis (inside the file)
	cursor_y:        int, // Where the cursor lies along the Y axis (inside the file)
	rcursor_x:       int, // Where the cursor likes along the X axis (inside the file, as rendered)
}

g_state: State

die :: proc (format: string, args: ..any) -> ! {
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
	raw.c_iflag -= {.BRKINT, .ICRNL, .INPCK, .ISTRIP, .IXON}
	raw.c_lflag -= {.ECHO, .ICANON, .IEXTEN, .ISIG}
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

cursor_x_to_rcursor_x :: proc (row: Row, cursor_x: int) -> (rcursor_x: int) {
	rcursor_x = 0
	for idx in 0..<cursor_x {
		if row.raw[idx] == '\t' {
			rcursor_x += (TAB_STOP - 1) - (rcursor_x % TAB_STOP)
		}
		rcursor_x += 1
	}
	return
}

update_row :: proc (r: ^Row) {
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

// TODO: move row append and inject to separate procs
// TODO: double check if we need to split in insert row, append row, etc.
insert_character :: proc (b: byte) {
	if g_state.cursor_y == len(g_state.file_rows) {
		append(&g_state.file_rows, Row{})
	}
	current_row := &g_state.file_rows[g_state.cursor_y]
	at := clamp(g_state.cursor_x, 0, len(current_row.raw))
	inject_at(&current_row.raw, at, b)
	update_row(current_row)
	g_state.cursor_x += 1
}

open_file :: proc (filename: string) {
	data, err := os.read_entire_file(filename, context.allocator)
	if err != nil {
		die("read_entire_file failure: %v", err)
	}
	defer delete(data)
	it := data
	for line in bytes.split_iterator(&it, {'\n'}) {
		row := Row{}
		append(&row.raw, ..bytes.trim_right(line, {'\r'}))
		update_row(&row)
		append(&g_state.file_rows, row)
	}
	delete(g_state.filename)
	g_state.filename = str.clone(filename)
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
	if linux.ioctl(psx.STDOUT_FILENO, linux.TIOCGWINSZ, uintptr(&ws)) == 0 {
		w := int(ws.col)
		h := int(ws.row)
		if w <= 0 || h <= 0 {
			die("Terminal reported zero window size", psx.strerror(psx.errno()))
		}
		g_state.n_screen_cols, g_state.n_screen_rows = w, h
	} else {
		die("ioctl failure: %s", psx.strerror(psx.errno()))
	}

	// Second-to-last row is reserved for the statusline.
	// Last row (bottom of the screen) is reserved for the status message
	g_state.n_screen_rows -= 2

	g_state.sb = str.builder_make()

	// Used for logging: we log to a file since printing to stdout isn't
	// really practical here
	g_state.logs_filename = "logs"
}

log :: proc(format: string, args: ..any) -> (ok: bool) {
	f, err := os.open(g_state.logs_filename, os.File_Flags{.Append,.Create,.Write})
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

read_key :: proc() -> (int, bool) {
	c: byte
	err: os.Error
	// read_byte errors when there's no data to read (EOF).
	// We don't treat EOF as an error, since we've set
	// VMIN to 0 and VTIME to 1 in enable_raw_mode
	for c, err = io.read_byte(g_state.in_stream); err == .EOF; {
		c, err = io.read_byte(g_state.in_stream)
	}
	// If there was an actual read_byte error, early return
	if err != nil {
		return ESC, false
	}

	if (c == ESC) {
		seq0, err0 := io.read_byte(g_state.in_stream)
		if err0 != nil {
			if err0 == .EOF {
				return ESC, true
			}
			return ESC, false
		}
		seq1, err1 := io.read_byte(g_state.in_stream)
		if err1 != nil {
			if err1 == .EOF {
				return ESC, true
			}
			return ESC, false
		}
		if seq0 == '[' {
			if seq1 >= '0' && seq1 <= '9' {
				seq2, err2 := io.read_byte(g_state.in_stream)
				if err2 != nil {
					if err2 == .EOF {
						return ESC, true
					}
					return ESC, false
				}
				if seq2 == '~' {
					switch seq1 {
					case '1': return HOME_KEY, true
					case '3': return DEL_KEY, true
					case '4': return END_KEY, true
					case '5': return PAGE_UP, true
					case '6': return PAGE_DOWN, true
					case '7': return HOME_KEY, true
					case '8': return END_KEY, true
					}
				}
			} else
			{
				switch seq1 {
				case 'A': return ARROW_UP, true
				case 'B': return ARROW_DOWN, true
				case 'C': return ARROW_RIGHT, true
				case 'D': return ARROW_LEFT, true
				case 'H': return HOME_KEY, true
				case 'F': return END_KEY, true
				}
			}
		} else if seq0 == 'O' {
			switch seq1 {
			case 'H': return HOME_KEY, true
			case 'F': return END_KEY, true
			}
		}
		return ESC, true
	}
	return int(c), true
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

process_keypress :: proc() -> (keep_running: bool) {
	b, ok := read_key()
	if ok {
		switch b {
		// Ctrl+Q to exit
		case CTRL_Q: return
		case ARROW_LEFT: fallthrough
		case ARROW_DOWN: fallthrough
		case ARROW_UP: fallthrough
		case ARROW_RIGHT: move_cursor(b)
		case HOME_KEY: g_state.cursor_x = 0
		case END_KEY:
			{
				if g_state.cursor_y < len(g_state.file_rows) {
					current_row := g_state.file_rows[g_state.cursor_y]
					g_state.cursor_x = len(current_row.raw)
				}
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
		case: insert_character(byte(b))
		}
	} else {
		return
	}
	return true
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

	n_rows := len(g_state.file_rows)
	sbuf, rbuf: [80]byte
	status: string
	if n_rows > 0 {
		status = fmt.bprintf(sbuf[:], "%s - %d lines", name, n_rows)
	} else {
		status = fmt.bprintf(sbuf[:], "%s", name)
	}

	n := min(len(status), g_state.n_screen_cols)
	str.write_string(sb, status[:n])

	rstatus := fmt.bprintf(rbuf[:], "%d/%d", g_state.cursor_y + 1, len(g_state.file_rows))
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
	// TODO: error handling
	os.write(os.stdout, g_state.sb.buf[:])
}

set_status_msg :: proc(format: string, args: ..any) {
	g_state.status_msg_len = len(fmt.bprintf(g_state.status_msg[:], format, ..args))
	g_state.status_msg_time = time.tick_now()
}

main :: proc() {
	enable_raw_mode()
	init()
	if (len(os.args) > 1) {
		open_file(os.args[1])
	}

	set_status_msg("HELP: Ctrl-Q to quit")

	for {
		refresh_screen()
		if !process_keypress() {
			os.write_string(os.stdout, string(CLEAR_SCREEN + CURSOR_TOP_LEFT))
			break
		}
	}
}

