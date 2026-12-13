// --- [TYPES] ---------------------------------------------------------------------------

pub trait Defaults {
    const VALUE: u32 = 1;
}

pub trait Required {
    const COUNT: u32;
}

pub impl(crate) trait Sealed {
    const MINIMUM: u16; //~ duplicate_trait_constant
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

impl Sealed for First {
    const MINIMUM: u16 = 3;
}

impl Sealed for Last {
    const MINIMUM: u16 = 3;
}

#[must_use]
pub fn values() -> [u32; 6] { [First::VALUE, Last::VALUE, First::COUNT, Last::COUNT, u32::from(First::MINIMUM), u32::from(Last::MINIMUM)] }
#![feature(impl_restriction)]

