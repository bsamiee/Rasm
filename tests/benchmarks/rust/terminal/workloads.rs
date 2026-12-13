use rasm_bench::Case;

// --- [COMPOSITION] ---------------------------------------------------------------------

mod console;
#[cfg(unix)]
mod tui;

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    cfg_select! {
        unix => { console::cases().chain(tui::cases()) }
        _ => { console::cases() }
    }
}
