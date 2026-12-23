#![feature(impl_restriction)]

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

#[derive(Debug)]
struct First;

impl Defaults for First {
    const VALUE: u32 = 4;
}

impl Required for First {
    const COUNT: u32 = 2;
}

impl Sealed for First {
    const MINIMUM: u16 = 3;
}

#[derive(Debug)]
struct Last;

impl Defaults for Last {
    const VALUE: u32 = 4;
}

impl Required for Last {
    const COUNT: u32 = 2;
}

impl Sealed for Last {
    const MINIMUM: u16 = 3;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn values() -> [u32; 6] { [First::VALUE, Last::VALUE, First::COUNT, Last::COUNT, u32::from(First::MINIMUM), u32::from(Last::MINIMUM)] }
