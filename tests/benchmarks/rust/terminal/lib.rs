use rasm_bench::{BenchError, assert_digest};
use ratatui::layout::Rect;

use crate::frame::{Diff, Dirty};
use crate::keymap::{BindingBatch, Corpus};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub const NATIVE_SAMPLES: usize = 10;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub struct Case {
    pub name: &'static str,
    pub elements: u64,
    pub expected: u64,
    workload: Workload,
}

#[derive(Debug)]
enum Workload {
    Frame(Diff),
    Keymap(BindingBatch),
}

impl Case {
    pub fn measure(&mut self) -> Result<u64, BenchError> {
        match &mut self.workload {
            Workload::Frame(frame) => frame.measure(),
            Workload::Keymap(batch) => Ok(batch.measure()),
        }
    }

    pub fn verify(&mut self) -> Result<(), BenchError> { assert_digest(self.expected, self.measure()?) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn cases() -> Result<Vec<Case>, BenchError> {
    crossterm::style::force_color_output(true);
    let frames = [
        ("ratatui-diff/80x24-sparse", Rect::new(0, 0, 80, 24), Dirty::Sparse),
        ("ratatui-diff/80x24-full", Rect::new(0, 0, 80, 24), Dirty::Full),
        ("ratatui-diff/240x80-sparse", Rect::new(0, 0, 240, 80), Dirty::Sparse),
        ("ratatui-diff/240x80-full", Rect::new(0, 0, 240, 80), Dirty::Full),
    ]
    .into_iter()
    .map(|(name, area, dirty)| {
        let (frame, expected) = Diff::prepared(area, dirty)?;
        Ok(Case { name, elements: u64::from(area.area()), expected, workload: Workload::Frame(frame) })
    });
    let keys = [("binding-normalization/100k-ascii", Corpus::Ascii), ("binding-normalization/100k-unicode", Corpus::Unicode)].map(|(name, corpus)| {
        let (batch, expected) = BindingBatch::prepared(corpus);
        Ok(Case { name, elements: batch.len(), expected, workload: Workload::Keymap(batch) })
    });
    frames.chain(keys).collect()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod frame;
mod keymap;
