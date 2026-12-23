// --- [MODULES] -------------------------------------------------------------------------

mod r#sibling;

macro_rules! cycle {
    () => {
        #[path = "nested/../raw.rs"]
        mod cycle;
    };
}
