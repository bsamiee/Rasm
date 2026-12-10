use std::io::Write as _;

use rasm_bench::{BenchError, digest};
use ratatui::backend::{Backend as _, CrosstermBackend};
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::{Color, Modifier, Style};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
pub(crate) enum Dirty {
    Sparse,
    Full,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TILE_WIDTH: u16 = 4;
const SPARSE_STEP: usize = 31;
const BEFORE: &str = "柱אB";
const AFTER: &str = "梁مA";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Diff {
    before: Buffer,
    after: Buffer,
    bytes: Vec<u8>,
}

impl Diff {
    pub(crate) fn prepared(area: Rect, dirty: Dirty) -> Result<(Self, u64), BenchError> {
        let locations = || (0..area.height).flat_map(|y| (0..area.width).step_by(usize::from(TILE_WIDTH)).map(move |x| (x, y)));
        let changed = || {
            locations().enumerate().filter_map(move |(index, location)| match dirty {
                Dirty::Full => Some(location),
                Dirty::Sparse => index.is_multiple_of(SPARSE_STEP).then_some(location),
            })
        };
        let mut before = Buffer::empty(area);
        for (x, y) in locations() {
            before.set_string(x, y, BEFORE, Style::new());
        }
        let mut after = before.clone();
        for (x, y) in changed() {
            let fg = if y.is_multiple_of(2) { Color::Rgb(31, 125, 211) } else { Color::Indexed(220) };
            after.set_string(x, y, AFTER, Style::new().fg(fg).add_modifier(Modifier::BOLD));
        }
        let mut expected = Vec::new();
        let (mut prior, mut prior_color) = (None, None);
        for (x, y) in changed() {
            if prior != Some((x, y)) {
                write!(expected, "\x1b[{};{}H", y + 1, x + 1)?;
            }
            if prior.is_none() {
                expected.extend_from_slice(b"\x1b[1m");
            }
            let color = y % 2;
            if prior_color != Some(color) {
                expected.extend_from_slice(if color == 0 { b"\x1b[38;2;31;125;211;49m".as_slice() } else { b"\x1b[38;5;220;49m".as_slice() });
                prior_color = Some(color);
            }
            write!(expected, "梁\x1b[{};{}HمA", y + 1, x + 3)?;
            prior = Some((x + TILE_WIDTH, y));
        }
        expected.extend_from_slice(b"\x1b[39m\x1b[49m\x1b[59m\x1b[0m");
        Ok((Self { before, after, bytes: Vec::with_capacity(expected.len()) }, digest(&expected)))
    }

    pub(crate) fn measure(&mut self) -> Result<u64, BenchError> {
        self.bytes.clear();
        CrosstermBackend::new(&mut self.bytes).draw(self.before.diff_iter(&self.after))?;
        Ok(digest(&self.bytes))
    }
}
