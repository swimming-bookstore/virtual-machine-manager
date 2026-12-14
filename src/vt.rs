//! Pure-Rust VT100 / xterm-256color / TrueColor terminal state machine, ANSI palette resolver,
//! and macOS keycode-to-escape-sequence translator.

const MAX_SCROLLBACK: usize = 3_000;

pub const STYLE_BOLD: u8 = 1 << 0;
pub const STYLE_DIM: u8 = 1 << 1;
pub const STYLE_ITALIC: u8 = 1 << 2;
pub const STYLE_UNDERLINE: u8 = 1 << 3;
pub const STYLE_INVERSE: u8 = 1 << 4;
pub const STYLE_HIDDEN: u8 = 1 << 5;

pub const COLOR_DEFAULT_FG: u8 = 0;
pub const COLOR_DEFAULT_BG: u8 = 1;
pub const COLOR_ANSI: u8 = 2;
pub const COLOR_RGB: u8 = 3;

pub const MOD_SHIFT: u32 = 1 << 0;
pub const MOD_OPTION: u32 = 1 << 1;
pub const MOD_CONTROL: u32 = 1 << 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Color {
    DefaultFg,
    DefaultBg,
    Ansi(u8),
    Rgb(u8, u8, u8),
}

impl Color {
    fn pack(self) -> (u8, u8, u8, u8) {
        match self {
            Self::DefaultFg => (COLOR_DEFAULT_FG, 0, 0, 0),
            Self::DefaultBg => (COLOR_DEFAULT_BG, 0, 0, 0),
            Self::Ansi(idx) => (COLOR_ANSI, idx, 0, 0),
            Self::Rgb(r, g, b) => (COLOR_RGB, r, g, b),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cell {
    pub ch: char,
    pub extra: Option<Box<str>>,
    pub fg: Color,
    pub bg: Color,
    pub style: u8,
    pub continuation: bool,
}

impl Default for Cell {
    fn default() -> Self {
        Self {
            ch: ' ',
            extra: None,
            fg: Color::DefaultFg,
            bg: Color::DefaultBg,
            style: 0,
            continuation: false,
        }
    }
}

/// FFI-friendly cell snapshot with both semantic attributes and pre-resolved sRGB `0xRRGGBBAA` colors.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct RawVtCell {
    pub codepoint: u32,
    pub resolved_fg: u32,
    pub resolved_bg: u32,
    pub fg_tag: u8,
    pub fg_r: u8,
    pub fg_g: u8,
    pub fg_b: u8,
    pub bg_tag: u8,
    pub bg_r: u8,
    pub bg_g: u8,
    pub bg_b: u8,
    pub style: u8,
    pub continuation: u8,
    pub has_extra: u8,
    pub _pad: u8,
}

const DEFAULT_FG_RGBA: u32 = 0xE7EA_F0FF;
const DEFAULT_BG_RGBA: u32 = 0x1112_16FF;

const ANSI16_RGB: [(u8, u8, u8); 16] = [
    (41, 43, 51),    // 0 black
    (237, 94, 99),   // 1 red
    (102, 209, 133), // 2 green
    (235, 194, 92),  // 3 yellow
    (107, 163, 247), // 4 blue
    (199, 133, 242), // 5 magenta
    (89, 209, 219),  // 6 cyan
    (209, 214, 224), // 7 white
    (110, 117, 133), // 8 bright black
    (250, 130, 135), // 9 bright red
    (133, 230, 161), // 10 bright green
    (247, 214, 122), // 11 bright yellow
    (143, 191, 252), // 12 bright blue
    (217, 163, 250), // 13 bright magenta
    (125, 230, 237), // 14 bright cyan
    (247, 250, 252), // 15 bright white
];

pub fn resolve_color(color: Color, is_fg: bool, bold: bool, dim: bool) -> u32 {
    let (r, g, b) = match color {
        Color::DefaultFg => return if dim && is_fg { (DEFAULT_FG_RGBA & 0xFFFF_FF00) | 0x9E } else { DEFAULT_FG_RGBA },
        Color::DefaultBg => return DEFAULT_BG_RGBA,
        Color::Ansi(idx) => {
            if idx < 8 && bold && is_fg {
                ANSI16_RGB[usize::from(idx) + 8]
            } else if idx < 16 {
                ANSI16_RGB[usize::from(idx)]
            } else if idx < 232 {
                let v = idx - 16;
                let cube = |n: u8| if n == 0 { 0 } else { 55u8.saturating_add(n.saturating_mul(40)) };
                (cube(v / 36), cube((v / 6) % 6), cube(v % 6))
            } else {
                let gray = 8u8.saturating_add((idx - 232).saturating_mul(10));
                (gray, gray, gray)
            }
        }
        Color::Rgb(r, g, b) => (r, g, b),
    };
    let alpha: u8 = if dim && is_fg { 158 } else { 255 };
    (u32::from(r) << 24) | (u32::from(g) << 16) | (u32::from(b) << 8) | u32::from(alpha)
}

impl Cell {
    pub fn to_raw(&self) -> RawVtCell {
        let (fg_tag, fg_r, fg_g, fg_b) = self.fg.pack();
        let (bg_tag, bg_r, bg_g, bg_b) = self.bg.pack();
        let bold = self.style & STYLE_BOLD != 0;
        let dim = self.style & STYLE_DIM != 0;
        let inv = self.style & STYLE_INVERSE != 0;
        let resolved_fg = if inv {
            resolve_color(self.bg, false, false, false)
        } else {
            resolve_color(self.fg, true, bold, dim)
        };
        let resolved_bg = if inv {
            resolve_color(self.fg, true, bold, false)
        } else if self.bg == Color::DefaultBg {
            0
        } else {
            resolve_color(self.bg, false, false, false)
        };
        RawVtCell {
            codepoint: u32::from(self.ch),
            resolved_fg,
            resolved_bg,
            fg_tag,
            fg_r,
            fg_g,
            fg_b,
            bg_tag,
            bg_r,
            bg_g,
            bg_b,
            style: self.style,
            continuation: u8::from(self.continuation),
            has_extra: u8::from(self.extra.is_some()),
            _pad: 0,
        }
    }

    pub(crate) fn push_grapheme(&self, out: &mut String) {
        out.push(self.ch);
        if let Some(extra) = &self.extra {
            out.push_str(extra);
        }
    }
}

#[derive(Clone, Copy, Default)]
struct SavedCursor {
    row: usize,
    col: usize,
    fg: Option<Color>,
    bg: Option<Color>,
    style: u8,
    g0_graphics: bool,
    g1_graphics: bool,
    use_g1: bool,
    wrap_pending: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ParseState {
    Ground,
    Escape,
    CharsetG0,
    CharsetG1,
    Csi,
    Osc,
    OscEscape,
}

pub struct Vt {
    cols: usize,
    rows: usize,
    grid: Vec<Vec<Cell>>,
    scrollback: Vec<Vec<Cell>>,
    cursor_row: usize,
    cursor_col: usize,
    cursor_visible: bool,
    app_cursor_keys: bool,
    bracketed_paste: bool,
    in_alt_screen: bool,
    window_title: String,
    shell_name: String,
    revision: u64,
    replies: Vec<String>,

    auto_wrap: bool,
    origin_mode: bool,
    wrap_pending: bool,
    scroll_top: usize,
    scroll_bottom: usize,
    cur_fg: Color,
    cur_bg: Color,
    cur_style: u8,
    g0_graphics: bool,
    g1_graphics: bool,
    use_g1: bool,
    saved_primary: SavedCursor,
    saved_alt: SavedCursor,
    primary_backup: Option<Vec<Vec<Cell>>>,

    state: ParseState,
    csi_private: Option<char>,
    csi_params: String,
    osc_buf: String,
}

impl Vt {
    pub fn new(cols: usize, rows: usize) -> Self {
        let c = cols.max(10);
        let r = rows.max(2);
        Self {
            cols: c,
            rows: r,
            grid: vec![vec![Cell::default(); c]; r],
            scrollback: Vec::new(),
            cursor_row: 0,
            cursor_col: 0,
            cursor_visible: true,
            app_cursor_keys: false,
            bracketed_paste: false,
            in_alt_screen: false,
            window_title: String::new(),
            shell_name: String::new(),
            revision: 0,
            replies: Vec::new(),
            auto_wrap: true,
            origin_mode: false,
            wrap_pending: false,
            scroll_top: 0,
            scroll_bottom: r - 1,
            cur_fg: Color::DefaultFg,
            cur_bg: Color::DefaultBg,
            cur_style: 0,
            g0_graphics: false,
            g1_graphics: false,
            use_g1: false,
            saved_primary: SavedCursor::default(),
            saved_alt: SavedCursor::default(),
            primary_backup: None,
            state: ParseState::Ground,
            csi_private: None,
            csi_params: String::new(),
            osc_buf: String::new(),
        }
    }

    pub fn cols(&self) -> usize { self.cols }
    pub fn rows(&self) -> usize { self.rows }
    pub fn scrollback_len(&self) -> usize { self.scrollback.len() }
    pub fn total_lines(&self) -> usize { self.scrollback.len() + self.rows }
    pub fn cursor_row(&self) -> usize { self.cursor_row }
    pub fn cursor_col(&self) -> usize { self.cursor_col }
    pub fn cursor_visible(&self) -> bool { self.cursor_visible }
    pub fn app_cursor_keys(&self) -> bool { self.app_cursor_keys }
    pub fn bracketed_paste(&self) -> bool { self.bracketed_paste }
    pub fn in_alt_screen(&self) -> bool { self.in_alt_screen }
    pub fn window_title(&self) -> &str { &self.window_title }
    pub fn shell_name(&self) -> &str { &self.shell_name }
    pub fn revision(&self) -> u64 { self.revision }

    pub fn take_replies(&mut self) -> Vec<String> {
        std::mem::take(&mut self.replies)
    }

    pub fn line(&self, abs_index: usize) -> Option<&[Cell]> {
        if abs_index < self.scrollback.len() {
            Some(&self.scrollback[abs_index])
        } else {
            let r = abs_index - self.scrollback.len();
            self.grid.get(r).map(Vec::as_slice)
        }
    }

    pub fn plain_text(&self) -> String {
        let mut lines: Vec<String> = Vec::with_capacity(self.scrollback.len() + self.rows);
        for row in &self.scrollback {
            lines.push(Self::trimmed_line(row));
        }
        for row in &self.grid {
            lines.push(Self::trimmed_line(row));
        }
        while lines.last().is_some_and(String::is_empty) {
            lines.pop();
        }
        lines.join("\n")
    }

    pub fn text_range(&self, start_line: isize, start_col: isize, end_line: isize, end_col: isize) -> String {
        let ((l0, c0), (l1, c1)) = if (start_line, start_col) <= (end_line, end_col) {
            ((start_line, start_col), (end_line, end_col))
        } else {
            ((end_line, end_col), (start_line, start_col))
        };
        if l1 < 0 {
            return String::new();
        }
        let lo_line = l0.max(0) as usize;
        // Clamp so a huge caller-supplied end line cannot spin through billions of missing rows.
        let hi_line = (l1 as usize).min(self.total_lines().saturating_sub(1));
        let mut pieces = Vec::new();
        for line_idx in lo_line..=hi_line {
            let Some(cells) = self.line(line_idx) else {
                continue;
            };
            let s_col = if line_idx as isize == l0 {
                c0.max(0).min(cells.len() as isize) as usize
            } else {
                0
            };
            let e_col = if line_idx as isize == l1 {
                c1.max(0).min(cells.len() as isize) as usize
            } else {
                cells.len()
            };
            if s_col <= e_col && s_col < cells.len() {
                let mut slice = String::new();
                for cell in &cells[s_col..e_col.min(cells.len())] {
                    if !cell.continuation {
                        cell.push_grapheme(&mut slice);
                    }
                }
                if line_idx == hi_line {
                    pieces.push(slice);
                } else {
                    pieces.push(slice.trim_end().to_string());
                }
            } else {
                pieces.push(String::new());
            }
        }
        pieces.join("\n")
    }

    fn trimmed_line(cells: &[Cell]) -> String {
        let mut end = cells.len();
        while end > 0 && cells[end - 1].ch == ' ' && cells[end - 1].extra.is_none() && !cells[end - 1].continuation {
            end -= 1;
        }
        let mut out = String::with_capacity(end);
        for cell in &cells[..end] {
            if !cell.continuation {
                cell.push_grapheme(&mut out);
            }
        }
        out
    }

    pub fn clear_scrollback_and_screen(&mut self) {
        self.scrollback.clear();
        if let Some(backup) = &mut self.primary_backup {
            for row in backup {
                row.fill(Cell::default());
            }
        }
        let blank = self.blank_cell();
        for row in &mut self.grid {
            row.fill(blank.clone());
        }
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.wrap_pending = false;
        self.bump();
    }

    pub fn reset(&mut self) {
        self.scrollback.clear();
        self.primary_backup = None;
        self.in_alt_screen = false;
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.cursor_visible = true;
        self.app_cursor_keys = false;
        self.bracketed_paste = false;
        self.auto_wrap = true;
        self.origin_mode = false;
        self.wrap_pending = false;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.cur_fg = Color::DefaultFg;
        self.cur_bg = Color::DefaultBg;
        self.cur_style = 0;
        self.g0_graphics = false;
        self.g1_graphics = false;
        self.use_g1 = false;
        self.window_title.clear();
        self.shell_name.clear();
        self.state = ParseState::Ground;
        self.csi_private = None;
        self.csi_params.clear();
        self.osc_buf.clear();
        self.grid = vec![vec![Cell::default(); self.cols]; self.rows];
        self.bump();
    }

    pub fn prepare_for_new_session(&mut self) {
        if self.in_alt_screen {
            self.leave_alt_screen();
        }
        self.cursor_visible = true;
        self.app_cursor_keys = false;
        self.bracketed_paste = false;
        self.auto_wrap = true;
        self.origin_mode = false;
        self.wrap_pending = false;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.cur_fg = Color::DefaultFg;
        self.cur_bg = Color::DefaultBg;
        self.cur_style = 0;
        self.g0_graphics = false;
        self.g1_graphics = false;
        self.use_g1 = false;
        self.state = ParseState::Ground;
        self.csi_private = None;
        self.csi_params.clear();
        self.osc_buf.clear();
        self.shell_name.clear();
        if self.cursor_col > 0 || (self.cursor_row < self.rows && !Self::trimmed_line(&self.grid[self.cursor_row]).is_empty()) {
            self.cursor_col = 0;
            self.line_feed();
        }
        self.bump();
    }

    fn resize_rows(rows_buf: &[Vec<Cell>], new_cols: usize, new_rows: usize) -> Vec<Vec<Cell>> {
        let mut out = Vec::with_capacity(new_rows);
        for row_idx in 0..new_rows {
            if let Some(existing) = rows_buf.get(row_idx) {
                let mut row = existing.clone();
                if row.len() < new_cols {
                    row.resize(new_cols, Cell::default());
                } else if row.len() > new_cols {
                    let cut_continuation = row[new_cols].continuation;
                    row.truncate(new_cols);
                    // Prevent half of a wide glyph from dangling at the right edge after shrink.
                    if cut_continuation && new_cols > 0 {
                        row[new_cols - 1] = Cell::default();
                    }
                }
                out.push(row);
            } else {
                out.push(vec![Cell::default(); new_cols]);
            }
        }
        out
    }

    pub fn resize(&mut self, new_cols: usize, new_rows: usize) {
        let c = new_cols.max(10);
        let r = new_rows.max(2);
        if c == self.cols && r == self.rows {
            return;
        }
        if !self.in_alt_screen && r < self.rows && self.cursor_row >= r {
            let shift = (self.cursor_row - (r - 1)).min(self.rows - r);
            for row in self.grid.drain(..shift).collect::<Vec<_>>() {
                self.append_scrollback(row);
            }
            self.cursor_row -= shift;
        }
        self.grid = Self::resize_rows(&self.grid, c, r);
        if let Some(backup) = &self.primary_backup {
            self.primary_backup = Some(Self::resize_rows(backup, c, r));
        }
        self.cols = c;
        self.rows = r;
        self.scroll_top = 0;
        self.scroll_bottom = r - 1;
        self.cursor_row = self.cursor_row.min(r - 1);
        self.cursor_col = self.cursor_col.min(c - 1);
        self.wrap_pending = false;
        self.bump();
    }

    pub fn feed(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        for ch in text.chars() {
            self.process(ch);
        }
        self.bump();
    }

    fn bump(&mut self) {
        self.revision = self.revision.wrapping_add(1);
    }

    fn blank_cell(&self) -> Cell {
        Cell {
            ch: ' ',
            extra: None,
            fg: self.cur_fg,
            bg: self.cur_bg,
            style: 0,
            continuation: false,
        }
    }

    fn append_scrollback(&mut self, row: Vec<Cell>) {
        if self.in_alt_screen {
            return;
        }
        self.scrollback.push(row);
        if self.scrollback.len() > MAX_SCROLLBACK {
            let excess = self.scrollback.len() - MAX_SCROLLBACK;
            self.scrollback.drain(..excess);
        }
    }

    fn process(&mut self, ch: char) {
        let v = u32::from(ch);
        if self.state != ParseState::Osc && self.state != ParseState::OscEscape {
            match v {
                0x00 | 0x07 => return,
                0x08 => {
                    self.wrap_pending = false;
                    self.cursor_col = self.cursor_col.saturating_sub(1);
                    return;
                }
                0x09 => {
                    self.wrap_pending = false;
                    let next = ((self.cursor_col / 8) + 1) * 8;
                    self.cursor_col = next.min(self.cols - 1);
                    return;
                }
                0x0A..=0x0C => {
                    self.wrap_pending = false;
                    self.line_feed();
                    return;
                }
                0x0D => {
                    self.wrap_pending = false;
                    self.cursor_col = 0;
                    return;
                }
                0x0E => {
                    self.use_g1 = true;
                    return;
                }
                0x0F => {
                    self.use_g1 = false;
                    return;
                }
                0x1B => {
                    self.state = ParseState::Escape;
                    self.csi_private = None;
                    self.csi_params.clear();
                    return;
                }
                _ => {}
            }
        }

        match self.state {
            ParseState::Ground => {
                if v != 0x7F && v >= 0x20 {
                    self.put_char(ch);
                }
            }
            ParseState::Escape => match ch {
                '[' => {
                    self.state = ParseState::Csi;
                    self.csi_private = None;
                    self.csi_params.clear();
                }
                ']' => {
                    self.state = ParseState::Osc;
                    self.osc_buf.clear();
                }
                '(' => self.state = ParseState::CharsetG0,
                ')' => self.state = ParseState::CharsetG1,
                '7' => {
                    self.save_cursor();
                    self.state = ParseState::Ground;
                }
                '8' => {
                    self.restore_cursor();
                    self.state = ParseState::Ground;
                }
                'D' => {
                    self.wrap_pending = false;
                    self.line_feed();
                    self.state = ParseState::Ground;
                }
                'E' => {
                    self.wrap_pending = false;
                    self.cursor_col = 0;
                    self.line_feed();
                    self.state = ParseState::Ground;
                }
                'M' => {
                    self.wrap_pending = false;
                    self.reverse_index();
                    self.state = ParseState::Ground;
                }
                'c' => {
                    self.reset();
                    self.state = ParseState::Ground;
                }
                _ => self.state = ParseState::Ground,
            },
            ParseState::CharsetG0 => {
                self.g0_graphics = ch == '0';
                self.state = ParseState::Ground;
            }
            ParseState::CharsetG1 => {
                self.g1_graphics = ch == '0';
                self.state = ParseState::Ground;
            }
            ParseState::Csi => {
                if self.csi_params.is_empty() && self.csi_private.is_none() && matches!(ch, '?' | '>' | '!') {
                    self.csi_private = Some(ch);
                } else if (0x20..=0x3F).contains(&v) {
                    if self.csi_params.len() < 64 {
                        self.csi_params.push(ch);
                    }
                } else if (0x40..=0x7E).contains(&v) {
                    self.dispatch_csi(ch);
                    self.state = ParseState::Ground;
                } else {
                    self.state = ParseState::Ground;
                }
            }
            ParseState::Osc => {
                if v == 0x07 {
                    self.finish_osc();
                    self.state = ParseState::Ground;
                } else if v == 0x1B {
                    self.state = ParseState::OscEscape;
                } else if self.osc_buf.len() < 512 {
                    self.osc_buf.push(ch);
                }
            }
            ParseState::OscEscape => {
                if ch == '\\' {
                    self.finish_osc();
                }
                self.state = ParseState::Ground;
            }
        }
    }

    fn clear_damaged_wide(&mut self, row: usize, col: usize) {
        if row >= self.rows || col >= self.cols {
            return;
        }
        let blank = self.blank_cell();
        if self.grid[row][col].continuation {
            self.grid[row][col] = blank.clone();
            if col > 0 {
                self.grid[row][col - 1] = blank;
            }
        } else if col + 1 < self.cols && self.grid[row][col + 1].continuation {
            self.grid[row][col + 1] = blank;
        }
    }

    fn put_char(&mut self, ch: char) {
        let graphics = if self.use_g1 { self.g1_graphics } else { self.g0_graphics };
        if !graphics && is_zero_width(ch) {
            let target_col = if self.wrap_pending {
                self.cols.checked_sub(1)
            } else {
                self.cursor_col.checked_sub(1)
            };
            if let Some(mut col) = target_col.filter(|&c| c < self.cols) {
                if self.grid[self.cursor_row][col].continuation && col > 0 {
                    col -= 1;
                }
                let cell = &mut self.grid[self.cursor_row][col];
                let mut s = cell.extra.take().map(String::from).unwrap_or_default();
                if s.len() < 16 {
                    s.push(ch);
                }
                cell.extra = Some(s.into_boxed_str());
            }
            return;
        }

        let mapped = if graphics { dec_graphics(ch) } else { ch };
        let wide = !graphics && is_wide(ch) && self.cols >= 2;

        if self.wrap_pending {
            self.wrap_pending = false;
            self.cursor_col = 0;
            self.line_feed();
        }
        if wide && self.cursor_col + 1 >= self.cols {
            let row = self.cursor_row;
            let col = self.cursor_col;
            self.clear_damaged_wide(row, col);
            self.grid[row][col] = self.blank_cell();
            if self.auto_wrap {
                self.cursor_col = 0;
                self.line_feed();
            } else {
                return;
            }
        }

        let row = self.cursor_row;
        let col = self.cursor_col;
        self.clear_damaged_wide(row, col);
        self.grid[row][col] = Cell {
            ch: mapped,
            extra: None,
            fg: self.cur_fg,
            bg: self.cur_bg,
            style: self.cur_style,
            continuation: false,
        };
        if wide {
            self.clear_damaged_wide(row, col + 1);
            self.grid[row][col + 1] = Cell {
                ch: ' ',
                extra: None,
                fg: self.cur_fg,
                bg: self.cur_bg,
                style: self.cur_style,
                continuation: true,
            };
            if col + 2 < self.cols {
                self.cursor_col = col + 2;
            } else if self.auto_wrap {
                self.cursor_col = self.cols - 1;
                self.wrap_pending = true;
            }
        } else if col + 1 < self.cols {
            self.cursor_col = col + 1;
        } else if self.auto_wrap {
            self.wrap_pending = true;
        }
    }

    fn line_feed(&mut self) {
        if self.cursor_row == self.scroll_bottom {
            self.scroll_up_region(1, self.scroll_top == 0);
        } else if self.cursor_row + 1 < self.rows {
            self.cursor_row += 1;
        }
    }

    fn reverse_index(&mut self) {
        if self.cursor_row == self.scroll_top {
            self.scroll_down_region(1);
        } else if self.cursor_row > 0 {
            self.cursor_row -= 1;
        }
    }

    fn scroll_up_region(&mut self, count: usize, capture_scrollback: bool) {
        let top = self.scroll_top.min(self.rows - 1);
        let bot = self.scroll_bottom.min(self.rows - 1).max(top);
        let n = count.max(1).min(bot - top + 1);
        let blank = self.blank_cell();
        for _ in 0..n {
            let removed = self.grid.remove(top);
            if capture_scrollback {
                self.append_scrollback(removed);
            }
            self.grid.insert(bot, vec![blank.clone(); self.cols]);
        }
    }

    fn scroll_down_region(&mut self, count: usize) {
        let top = self.scroll_top.min(self.rows - 1);
        let bot = self.scroll_bottom.min(self.rows - 1).max(top);
        let n = count.max(1).min(bot - top + 1);
        let blank = self.blank_cell();
        for _ in 0..n {
            self.grid.remove(bot);
            self.grid.insert(top, vec![blank.clone(); self.cols]);
        }
    }

    fn save_cursor(&mut self) {
        let snap = SavedCursor {
            row: self.cursor_row,
            col: self.cursor_col,
            fg: Some(self.cur_fg),
            bg: Some(self.cur_bg),
            style: self.cur_style,
            g0_graphics: self.g0_graphics,
            g1_graphics: self.g1_graphics,
            use_g1: self.use_g1,
            wrap_pending: self.wrap_pending,
        };
        if self.in_alt_screen {
            self.saved_alt = snap;
        } else {
            self.saved_primary = snap;
        }
    }

    fn restore_cursor(&mut self) {
        let snap = if self.in_alt_screen { self.saved_alt } else { self.saved_primary };
        self.cursor_row = snap.row.min(self.rows - 1);
        self.cursor_col = snap.col.min(self.cols - 1);
        self.cur_fg = snap.fg.unwrap_or(Color::DefaultFg);
        self.cur_bg = snap.bg.unwrap_or(Color::DefaultBg);
        self.cur_style = snap.style;
        self.g0_graphics = snap.g0_graphics;
        self.g1_graphics = snap.g1_graphics;
        self.use_g1 = snap.use_g1;
        self.wrap_pending = snap.wrap_pending;
    }

    fn enter_alt_screen(&mut self, clear: bool) {
        if self.in_alt_screen {
            return;
        }
        self.save_cursor();
        self.primary_backup = Some(self.grid.clone());
        self.in_alt_screen = true;
        self.origin_mode = false;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        if clear {
            self.grid = vec![vec![Cell::default(); self.cols]; self.rows];
            self.cursor_row = 0;
            self.cursor_col = 0;
            self.wrap_pending = false;
        }
    }

    fn leave_alt_screen(&mut self) {
        if !self.in_alt_screen {
            return;
        }
        if let Some(backup) = self.primary_backup.take() {
            self.grid = backup;
        }
        self.in_alt_screen = false;
        self.origin_mode = false;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.restore_cursor();
    }

    fn finish_osc(&mut self) {
        let Some((code, payload)) = self.osc_buf.split_once(';') else {
            return;
        };
        if code == "0" || code == "2" {
            self.window_title = payload.to_string();
        } else if code == "777" {
            if let Some(rest) = payload.strip_prefix("vmm-shell;") {
                let name = rest.trim();
                if !name.is_empty() {
                    self.shell_name = name.to_string();
                }
            }
        }
    }

    fn parse_nums(&self) -> Vec<usize> {
        if self.csi_params.is_empty() {
            return Vec::new();
        }
        self.csi_params
            .split(';')
            // Clamp so `cursor + n` arithmetic on hostile params cannot overflow.
            .map(|part| part.split(':').next().and_then(|s| s.parse().ok()).map_or(0, |n: usize| n.min(0xFFFF)))
            .collect()
    }

    fn parse_sgr_groups(&self) -> Vec<Vec<usize>> {
        if self.csi_params.is_empty() {
            return vec![vec![0]];
        }
        self.csi_params
            .split(';')
            .map(|g| g.split(':').map(|s| s.parse().unwrap_or(0)).collect())
            .collect()
    }

    fn erase_cols(&mut self, row: usize, start: usize, end: usize) {
        if row >= self.rows || start >= end || start >= self.cols {
            return;
        }
        let end = end.min(self.cols);
        self.clear_damaged_wide(row, start);
        if end > start {
            self.clear_damaged_wide(row, end - 1);
        }
        let blank = self.blank_cell();
        for c in start..end {
            self.grid[row][c] = blank.clone();
        }
    }

    fn dispatch_csi(&mut self, final_ch: char) {
        let nums = self.parse_nums();
        let p0 = nums.first().copied().unwrap_or(0);

        if self.csi_private == Some('>') {
            if final_ch == 'c' && (nums.is_empty() || p0 == 0) {
                self.replies.push("\x1b[>0;10;1c".to_string());
            }
            return;
        }

        if self.csi_private == Some('?') {
            let enable = final_ch == 'h';
            if final_ch != 'h' && final_ch != 'l' {
                return;
            }
            for mode in nums {
                match mode {
                    1 => self.app_cursor_keys = enable,
                    6 => {
                        self.origin_mode = enable;
                        self.wrap_pending = false;
                        self.cursor_row = if self.origin_mode { self.scroll_top } else { 0 };
                        self.cursor_col = 0;
                    }
                    7 => self.auto_wrap = enable,
                    25 => self.cursor_visible = enable,
                    47 | 1047 | 1049 => {
                        if enable {
                            self.enter_alt_screen(true);
                        } else {
                            self.leave_alt_screen();
                        }
                    }
                    2004 => self.bracketed_paste = enable,
                    _ => {}
                }
            }
            return;
        }
        if self.csi_private.is_some() {
            return;
        }

        match final_ch {
            'A' => {
                self.wrap_pending = false;
                let floor = if self.cursor_row >= self.scroll_top { self.scroll_top } else { 0 };
                self.cursor_row = self.cursor_row.saturating_sub(p0.max(1)).max(floor);
            }
            'B' => {
                self.wrap_pending = false;
                let ceil = if self.cursor_row <= self.scroll_bottom { self.scroll_bottom } else { self.rows - 1 };
                self.cursor_row = (self.cursor_row + p0.max(1)).min(ceil);
            }
            'C' => {
                self.wrap_pending = false;
                self.cursor_col = (self.cursor_col + p0.max(1)).min(self.cols - 1);
            }
            'D' => {
                self.wrap_pending = false;
                self.cursor_col = self.cursor_col.saturating_sub(p0.max(1));
            }
            'E' => {
                self.wrap_pending = false;
                self.cursor_col = 0;
                self.cursor_row = (self.cursor_row + p0.max(1)).min(self.rows - 1);
            }
            'F' => {
                self.wrap_pending = false;
                self.cursor_col = 0;
                self.cursor_row = self.cursor_row.saturating_sub(p0.max(1));
            }
            'G' | '`' => {
                self.wrap_pending = false;
                self.cursor_col = (p0.max(1) - 1).min(self.cols - 1);
            }
            'd' => {
                self.wrap_pending = false;
                self.cursor_row = (p0.max(1) - 1).min(self.rows - 1);
            }
            'H' | 'f' => {
                self.wrap_pending = false;
                let r_rel = nums.first().copied().unwrap_or(1).max(1) - 1;
                let c = nums.get(1).copied().unwrap_or(1).max(1) - 1;
                let r_base = if self.origin_mode { self.scroll_top } else { 0 };
                let r_limit = if self.origin_mode { self.scroll_bottom } else { self.rows - 1 };
                self.cursor_row = (r_base + r_rel).max(r_base).min(r_limit);
                self.cursor_col = c.min(self.cols - 1);
            }
            'J' => {
                self.wrap_pending = false;
                let blank = self.blank_cell();
                let row = self.cursor_row;
                let col = self.cursor_col;
                match p0 {
                    0 => {
                        self.erase_cols(row, col, self.cols);
                        for r in (row + 1)..self.rows {
                            self.grid[r].fill(blank.clone());
                        }
                    }
                    1 => {
                        for r in 0..row {
                            self.grid[r].fill(blank.clone());
                        }
                        self.erase_cols(row, 0, col + 1);
                    }
                    2 => {
                        for r in 0..self.rows {
                            self.grid[r].fill(blank.clone());
                        }
                    }
                    3 => {
                        self.scrollback.clear();
                        for r in 0..self.rows {
                            self.grid[r].fill(blank.clone());
                        }
                    }
                    _ => {}
                }
            }
            'K' => {
                self.wrap_pending = false;
                let row = self.cursor_row;
                let col = self.cursor_col;
                match p0 {
                    0 => self.erase_cols(row, col, self.cols),
                    1 => self.erase_cols(row, 0, col + 1),
                    2 => self.erase_cols(row, 0, self.cols),
                    _ => {}
                }
            }
            'L' => {
                if self.cursor_row >= self.scroll_top && self.cursor_row <= self.scroll_bottom {
                    self.wrap_pending = false;
                    let n = p0.max(1).min(self.scroll_bottom - self.cursor_row + 1);
                    let blank = self.blank_cell();
                    for _ in 0..n {
                        self.grid.remove(self.scroll_bottom);
                        self.grid.insert(self.cursor_row, vec![blank.clone(); self.cols]);
                    }
                }
            }
            'M' => {
                if self.cursor_row >= self.scroll_top && self.cursor_row <= self.scroll_bottom {
                    self.wrap_pending = false;
                    let n = p0.max(1).min(self.scroll_bottom - self.cursor_row + 1);
                    let blank = self.blank_cell();
                    for _ in 0..n {
                        self.grid.remove(self.cursor_row);
                        self.grid.insert(self.scroll_bottom, vec![blank.clone(); self.cols]);
                    }
                }
            }
            '@' => {
                self.wrap_pending = false;
                let row = self.cursor_row;
                let col = self.cursor_col;
                self.clear_damaged_wide(row, col);
                let n = p0.max(1).min(self.cols - col);
                let blank = self.blank_cell();
                self.grid[row].splice(col..col, std::iter::repeat_n(blank, n));
                let cut_cont = self.grid[row].get(self.cols).is_some_and(|c| c.continuation);
                self.grid[row].truncate(self.cols);
                if cut_cont && self.cols > 0 {
                    self.grid[row][self.cols - 1] = self.blank_cell();
                }
            }
            'P' => {
                self.wrap_pending = false;
                let row = self.cursor_row;
                let col = self.cursor_col;
                let n = p0.max(1).min(self.cols - col);
                self.clear_damaged_wide(row, col);
                if col + n > 0 {
                    self.clear_damaged_wide(row, col + n - 1);
                }
                let blank = self.blank_cell();
                self.grid[row].drain(col..col + n);
                self.grid[row].extend(std::iter::repeat_n(blank, n));
            }
            'X' => {
                self.wrap_pending = false;
                let end = (self.cursor_col + p0.max(1)).min(self.cols);
                self.erase_cols(self.cursor_row, self.cursor_col, end);
            }
            'S' => self.scroll_up_region(p0.max(1), false),
            'T' => self.scroll_down_region(p0.max(1)),
            'r' => {
                self.wrap_pending = false;
                let top = nums.first().copied().unwrap_or(1).max(1) - 1;
                let bot = nums.get(1).copied().filter(|&b| b > 0).unwrap_or(self.rows) - 1;
                if top < bot && bot < self.rows {
                    self.scroll_top = top;
                    self.scroll_bottom = bot;
                } else {
                    self.scroll_top = 0;
                    self.scroll_bottom = self.rows - 1;
                }
                self.cursor_row = if self.origin_mode { self.scroll_top } else { 0 };
                self.cursor_col = 0;
            }
            'c' => {
                if nums.is_empty() || p0 == 0 {
                    self.replies.push("\x1b[?62;22c".to_string());
                }
            }
            'n' => {
                if p0 == 5 {
                    self.replies.push("\x1b[0n".to_string());
                } else if p0 == 6 {
                    let rep_row = (if self.origin_mode {
                        self.cursor_row.saturating_sub(self.scroll_top)
                    } else {
                        self.cursor_row
                    }) + 1;
                    self.replies.push(format!("\x1b[{rep_row};{}R", self.cursor_col + 1));
                }
            }
            's' => self.save_cursor(),
            'u' => self.restore_cursor(),
            'm' => self.apply_sgr(&self.parse_sgr_groups()),
            _ => {}
        }
    }

    fn apply_sgr(&mut self, groups: &[Vec<usize>]) {
        let clamp_u8 = |v: usize| v.min(255) as u8;
        let mut i = 0;
        while i < groups.len() {
            let group = &groups[i];
            let code = group.first().copied().unwrap_or(0);
            match code {
                0 => {
                    self.cur_fg = Color::DefaultFg;
                    self.cur_bg = Color::DefaultBg;
                    self.cur_style = 0;
                }
                1 => {
                    self.cur_style = (self.cur_style | STYLE_BOLD) & !STYLE_DIM;
                }
                2 => {
                    self.cur_style = (self.cur_style | STYLE_DIM) & !STYLE_BOLD;
                }
                3 => self.cur_style |= STYLE_ITALIC,
                4 => {
                    if group.get(1) == Some(&0) {
                        self.cur_style &= !STYLE_UNDERLINE;
                    } else {
                        self.cur_style |= STYLE_UNDERLINE;
                    }
                }
                7 => self.cur_style |= STYLE_INVERSE,
                8 => self.cur_style |= STYLE_HIDDEN,
                22 => self.cur_style &= !(STYLE_BOLD | STYLE_DIM),
                23 => self.cur_style &= !STYLE_ITALIC,
                24 => self.cur_style &= !STYLE_UNDERLINE,
                27 => self.cur_style &= !STYLE_INVERSE,
                28 => self.cur_style &= !STYLE_HIDDEN,
                30..=37 => self.cur_fg = Color::Ansi((code - 30) as u8),
                39 => self.cur_fg = Color::DefaultFg,
                40..=47 => self.cur_bg = Color::Ansi((code - 40) as u8),
                49 => self.cur_bg = Color::DefaultBg,
                90..=97 => self.cur_fg = Color::Ansi((code - 90 + 8) as u8),
                100..=107 => self.cur_bg = Color::Ansi((code - 100 + 8) as u8),
                38 | 48 => {
                    let is_fg = code == 38;
                    let mut set_c = |c: Color| if is_fg { self.cur_fg = c } else { self.cur_bg = c };
                    if group.len() >= 3 && group[1] == 5 {
                        set_c(Color::Ansi(clamp_u8(group[2])));
                    } else if group.len() == 5 && group[1] == 2 {
                        set_c(Color::Rgb(clamp_u8(group[2]), clamp_u8(group[3]), clamp_u8(group[4])));
                    } else if group.len() >= 6 && group[1] == 2 {
                        set_c(Color::Rgb(clamp_u8(group[3]), clamp_u8(group[4]), clamp_u8(group[5])));
                    } else if i + 2 < groups.len() && groups[i + 1].first() == Some(&5) {
                        set_c(Color::Ansi(clamp_u8(groups[i + 2].first().copied().unwrap_or(0))));
                        i += 2;
                    } else if i + 4 < groups.len() && groups[i + 1].first() == Some(&2) {
                        set_c(Color::Rgb(
                            clamp_u8(groups[i + 2].first().copied().unwrap_or(0)),
                            clamp_u8(groups[i + 3].first().copied().unwrap_or(0)),
                            clamp_u8(groups[i + 4].first().copied().unwrap_or(0)),
                        ));
                        i += 4;
                    }
                }
                _ => {}
            }
            i += 1;
        }
    }

    pub fn format_paste(&self, text: &str) -> String {
        let normalized = text.replace("\r\n", "\r").replace('\n', "\r");
        if self.bracketed_paste {
            format!("\x1b[200~{normalized}\x1b[201~")
        } else {
            normalized
        }
    }

    pub fn encode_key(&self, key_code: u16, mods: u32, chars: &str, bare_chars: &str) -> String {
        let shift = mods & MOD_SHIFT != 0;
        let option = mods & MOD_OPTION != 0;
        let control = mods & MOD_CONTROL != 0;
        let mod_code = 1 + usize::from(shift) + if option { 2 } else { 0 } + if control { 4 } else { 0 };
        let app = self.app_cursor_keys;

        let arrow = |ch: char| -> String {
            if mods == MOD_OPTION {
                if ch == 'D' {
                    return "\x1bb".to_string();
                }
                if ch == 'C' {
                    return "\x1bf".to_string();
                }
            }
            if mod_code > 1 {
                format!("\x1b[1;{mod_code}{ch}")
            } else if app {
                format!("\x1bO{ch}")
            } else {
                format!("\x1b[{ch}")
            }
        };

        let special: Option<String> = match key_code {
            36 | 76 => Some("\r".into()),
            48 => Some(if shift { "\x1b[Z".into() } else { "\t".into() }),
            51 => Some(if option { "\x1b\x7f".into() } else { "\x7f".into() }),
            53 => Some("\x1b".into()),
            117 => Some(if mod_code > 1 { format!("\x1b[3;{mod_code}~") } else { "\x1b[3~".into() }),
            126 => Some(arrow('A')),
            125 => Some(arrow('B')),
            124 => Some(arrow('C')),
            123 => Some(arrow('D')),
            115 => Some(if mod_code > 1 { format!("\x1b[1;{mod_code}H") } else if app { "\x1bOH".into() } else { "\x1b[H".into() }),
            119 => Some(if mod_code > 1 { format!("\x1b[1;{mod_code}F") } else if app { "\x1bOF".into() } else { "\x1b[F".into() }),
            116 => Some("\x1b[5~".into()),
            121 => Some("\x1b[6~".into()),
            122 => Some("\x1bOP".into()),
            120 => Some("\x1bOQ".into()),
            99 => Some("\x1bOR".into()),
            118 => Some("\x1bOS".into()),
            96 => Some("\x1b[15~".into()),
            97 => Some("\x1b[17~".into()),
            98 => Some("\x1b[18~".into()),
            100 => Some("\x1b[19~".into()),
            101 => Some("\x1b[20~".into()),
            109 => Some("\x1b[21~".into()),
            103 => Some("\x1b[23~".into()),
            111 => Some("\x1b[24~".into()),
            _ => None,
        };
        if let Some(seq) = special {
            return seq;
        }

        if control {
            if let Some(first) = bare_chars.chars().next() {
                let v = u32::from(first);
                let mapped = match first {
                    'a'..='z' => char::from_u32(v - 0x60),
                    'A'..='Z' => char::from_u32(v - 0x40),
                    ' ' | '@' => Some('\0'),
                    '[' => Some('\x1b'),
                    '\\' => Some('\x1c'),
                    ']' => Some('\x1d'),
                    '^' | '6' => Some('\x1e'),
                    '_' | '-' | '/' => Some('\x1f'),
                    _ => None,
                };
                if let Some(ctrl) = mapped {
                    return ctrl.to_string();
                }
            }
        }

        let strip_pua = |s: &str| -> String {
            s.chars().filter(|&c| !(0xF700..=0xF8FF).contains(&u32::from(c))).collect()
        };
        let filtered = strip_pua(chars);
        if filtered.is_empty() {
            return String::new();
        }
        if option {
            let bare_clean = strip_pua(bare_chars);
            if !bare_clean.is_empty() {
                return format!("\x1b{bare_clean}");
            }
        }
        filtered
    }
}

fn is_zero_width(ch: char) -> bool {
    let v = u32::from(ch);
    (0x0300..=0x036F).contains(&v)
        || (0x1AB0..=0x1AFF).contains(&v)
        || (0x1DC0..=0x1DFF).contains(&v)
        || (0x20D0..=0x20FF).contains(&v)
        || matches!(v, 0x200B..=0x200D)
        || (0xFE00..=0xFE0F).contains(&v)
        || (0xFE20..=0xFE2F).contains(&v)
        || (0xE0100..=0xE01EF).contains(&v)
}

fn is_wide(ch: char) -> bool {
    let v = u32::from(ch);
    (0x1100..=0x115F).contains(&v)
        || (0x2E80..=0x303E).contains(&v)
        || (0x3041..=0x33BF).contains(&v)
        || (0x3400..=0x4DBF).contains(&v)
        || (0x4E00..=0xA4CF).contains(&v)
        || (0xAC00..=0xD7A3).contains(&v)
        || (0xF900..=0xFAFF).contains(&v)
        || (0xFE10..=0xFE19).contains(&v)
        || (0xFE30..=0xFE6F).contains(&v)
        || (0xFF01..=0xFF60).contains(&v)
        || (0xFFE0..=0xFFE6).contains(&v)
        || (0x1F300..=0x1FAFF).contains(&v)
        || (0x20000..=0x3FFFD).contains(&v)
}

fn dec_graphics(ch: char) -> char {
    match ch {
        'j' => '┘',
        'k' => '┐',
        'l' => '┌',
        'm' => '└',
        'n' => '┼',
        'q' => '─',
        't' => '├',
        'u' => '┤',
        'v' => '┴',
        'w' => '┬',
        'x' => '│',
        'a' => '▒',
        '`' => '◆',
        'f' => '°',
        'g' => '±',
        '~' => '·',
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vt_handles_sgr_osc_alt_screen_wide_and_resize_shrink_cleanly() {
        let mut vt = Vt::new(20, 4);
        vt.feed("\x1b]0;debian@vm: ~\x07\x1b]777;vmm-shell;bash\x07");
        assert_eq!(vt.window_title(), "debian@vm: ~");
        assert_eq!(vt.shell_name(), "bash");

        vt.feed("AB\x7fC\r\n🦀中!");
        assert_eq!(vt.cursor_col(), 5);
        assert_eq!(vt.plain_text(), "ABC\n🦀中!");

        // Erasing second cell of a wide character clears the damaged left half too.
        vt.feed("\x1b[2;2H\x1b[X");
        assert_eq!(vt.plain_text(), "ABC\n  中!");

        // Shrinking width across a wide character at column 9..10 must not leave half-wide glyph.
        let mut shrink = Vt::new(12, 3);
        shrink.feed("123456789🦀");
        assert_eq!(shrink.grid[0][9].ch, '🦀');
        assert!(shrink.grid[0][10].continuation);
        shrink.resize(10, 3);
        assert_eq!(shrink.grid[0][9].ch, ' ');
        assert!(!shrink.grid[0][9].continuation);

        // Key encoding and paste formatting
        assert_eq!(vt.encode_key(126, 0, "", ""), "\x1b[A");
        vt.feed("\x1b[?1h\x1b[?2004h");
        assert_eq!(vt.encode_key(126, 0, "", ""), "\x1bOA");
        assert_eq!(vt.encode_key(0, MOD_CONTROL, "\x03", "c"), "\x03");
        assert_eq!(vt.format_paste("a\nb"), "\x1b[200~a\rb\x1b[201~");
    }

    #[test]
    fn hostile_csi_params_and_selection_bounds_do_not_overflow_or_hang() {
        let mut vt = Vt::new(20, 4);
        vt.feed("\x1b[18446744073709551615B\x1b[18446744073709551615C\x1b[18446744073709551615X");
        assert_eq!((vt.cursor_row(), vt.cursor_col()), (3, 19));
        vt.feed("\x1b[1;1Hhi");
        assert!(vt.text_range(0, 0, isize::MAX, isize::MAX).starts_with("hi\n"));
    }
}
