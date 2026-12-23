use core::hint::black_box;

// --- [VALUES] --------------------------------------------------------------------------

const ALL: [Mode; 2] = [Mode::Fast, Mode::Slow];

const BOTH: &[Mode] = &[Mode::Fast, Mode::Slow]; //~ manual_variant_array

const HOT: [Mode; 1] = [Mode::Fast];

const PRIORITY: [Mode; 2] = [Mode::Slow, Mode::Fast];

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, strum::VariantArray)]
enum Mode {
    Fast,
    Slow,
}

impl Mode {
    const VARIANTS: &'static [Self] = &[Self::Fast];
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Published {
    Public,
    Private,
}

impl strum::VariantArray for Published {
    const VARIANTS: &'static [Self] = &[Self::Public];
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, strum::VariantArray)]
enum Visible {
    Shown,
    #[strum(disabled)]
    Hidden,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Measure<const DIM: usize> {
    Low,
    High,
}

#[derive(Debug, PartialEq, Eq)]
enum Resource {
    Open,
    Closed,
}

impl Drop for Resource {
    fn drop(&mut self) { black_box(self); }
}

#[derive(Debug, PartialEq, Eq)]
enum State {
    Open,
    Closed,
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    black_box(&([ALL.len(), HOT.len(), PRIORITY.len(), Mode::VARIANTS.len()], [Mode::Fast, Mode::Slow].contains(&Mode::Slow))); //~ manual_variant_array
    black_box([Measure::<4>::Low, Measure::<4>::High].contains(&Measure::<4>::High)); //~ manual_variant_array
    black_box([Mode::Fast, Mode::Slow].into_iter().count());
    black_box([State::Open, State::Closed].contains(&State::Open));
    black_box([Resource::Open, Resource::Closed].into_iter().take(1).count());
    black_box([Visible::Shown, Visible::Hidden].contains(&Visible::Hidden)); //~ manual_variant_array
    black_box((BOTH.len(), [Published::Public, Published::Private].contains(&Published::Private), <Published as strum::VariantArray>::VARIANTS.len()));
}
