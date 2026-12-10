use frame::{Diff, Dirty};
use keymap::BindingBatch;
use rasm_bench::{BenchError, assert_digest};
use ratatui::layout::Rect;

use crate::corpus::Corpus;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Case {
    expected: u64,
    workload: Workload,
}

#[derive(Debug)]
enum Workload {
    Ansi(Diff),
    Cells(Diff),
    Keymap(BindingBatch),
}

impl Case {
    pub(crate) fn measure(&mut self) -> Result<(), BenchError> {
        match &mut self.workload {
            Workload::Ansi(frame) => frame.ansi()?,
            Workload::Cells(frame) => frame.cells(),
            Workload::Keymap(batch) => batch.measure(),
        }
        Ok(())
    }

    pub(crate) fn verify(&mut self) -> Result<(), BenchError> {
        self.measure()?;
        self.verify_output()
    }

    pub(crate) fn verify_output(&self) -> Result<(), BenchError> {
        let actual = match &self.workload {
            Workload::Ansi(frame) => frame.ansi_digest(),
            Workload::Cells(frame) => frame.cells_digest(),
            Workload::Keymap(batch) => batch.digest(),
        };
        assert_digest(self.expected, actual)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn visit(mut run: impl FnMut(&'static str, u64, u64, Case) -> Result<(), BenchError>) -> Result<(), BenchError> {
    crossterm::style::force_color_output(true);
    let frames = [
        ("ratatui-diff/80x24-sparse", "ratatui-cell-diff/80x24-sparse", Rect::new(0, 0, 80, 24), Dirty::Sparse),
        ("ratatui-diff/80x24-full", "ratatui-cell-diff/80x24-full", Rect::new(0, 0, 80, 24), Dirty::Full),
        ("ratatui-diff/240x80-sparse", "ratatui-cell-diff/240x80-sparse", Rect::new(0, 0, 240, 80), Dirty::Sparse),
        ("ratatui-diff/240x80-full", "ratatui-cell-diff/240x80-full", Rect::new(0, 0, 240, 80), Dirty::Full),
    ];
    for (ansi, cells, area, dirty) in frames {
        let (frame, expected_ansi, expected_cells) = Diff::prepared(area, dirty)?;
        let elements = u64::from(area.area());
        run(cells, elements, expected_cells, Case { expected: expected_cells, workload: Workload::Cells(frame.clone()) })?;
        run(ansi, elements, expected_ansi, Case { expected: expected_ansi, workload: Workload::Ansi(frame) })?;
    }
    let keys = [
        ("binding-normalization/10k-ascii", Corpus::Ascii, 10_000),
        ("binding-normalization/100k-ascii", Corpus::Ascii, 100_000),
        ("binding-normalization/10k-unicode", Corpus::Unicode, 10_000),
        ("binding-normalization/100k-unicode", Corpus::Unicode, 100_000),
    ];
    for (name, corpus, count) in keys {
        let (batch, expected) = BindingBatch::prepared(corpus, count);
        let elements = batch.len();
        run(name, elements, expected, Case { expected, workload: Workload::Keymap(batch) })?;
    }
    Ok(())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod frame;
mod keymap;
