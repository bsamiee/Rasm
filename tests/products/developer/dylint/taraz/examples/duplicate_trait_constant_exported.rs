// --- [TYPES] ---------------------------------------------------------------------------

pub trait Defaults {
    const VALUE: u32 = 1;
}

pub trait Required {
    const COUNT: u32;
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
struct First;

#[derive(Debug)]
struct Last;

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Defaults for First {
    const VALUE: u32 = 4;
}

impl Defaults for Last {
    const VALUE: u32 = 4;
}

impl Required for First {
    const COUNT: u32 = 2;
}

impl Required for Last {
    const COUNT: u32 = 2;
}

#[must_use]
pub fn values() -> [u32; 4] { [First::VALUE, Last::VALUE, First::COUNT, Last::COUNT] }
