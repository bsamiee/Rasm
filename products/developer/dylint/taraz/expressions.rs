// --- [COMPOSITION] ---------------------------------------------------------------------

mod assertions;
mod explicit_iter_chain_zip;
mod integer_arithmetic;
mod let_discard;
mod needless_conversion_for_trait;
mod nested_logic;
mod qualified_clone;
mod redundant_clone_in_closure;
mod statement_control_flow;

rules! { Passes<'tcx>;
    integer_arithmetic,
    assertions,
    explicit_iter_chain_zip,
    let_discard,
    needless_conversion_for_trait,
    nested_logic,
    qualified_clone,
    redundant_clone_in_closure<'tcx>,
    statement_control_flow,
}
