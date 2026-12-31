use core::hint::black_box;

// --- [MODULES] -------------------------------------------------------------------------

#[path = "orphan_module/declared.rs"]
mod declared;

#[path = "orphan_module_target/shared.rs"]
mod shared;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[expect(unused_macro_rules, reason = "The `module` rule declares a module no expansion compiles")]
macro_rules! observed {
    (module) => {
        #[path = "orphan_module/undeclared.rs"]
        mod unused;
    };
    () => {
        declared::counted()
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box((observed!(), shared::SHARED)); }
