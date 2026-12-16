#![feature(const_trait_impl, default_field_values, deref_patterns, iter_next_chunk, iter_order_by, rustc_private, try_blocks)]

extern crate rustc_abi;
extern crate rustc_ast;
extern crate rustc_ast_pretty;
extern crate rustc_attr_ir;
extern crate rustc_attr_parsing;
extern crate rustc_crate_store;
extern crate rustc_data_structures;
extern crate rustc_errors;
extern crate rustc_expand;
extern crate rustc_feature;
extern crate rustc_hir;
extern crate rustc_hir_typeck;
extern crate rustc_infer;
extern crate rustc_lexer;
extern crate rustc_lint;
extern crate rustc_middle;
extern crate rustc_parse;
extern crate rustc_parse_format;
extern crate rustc_session;
extern crate rustc_span;
extern crate rustc_trait_selection;
extern crate rustc_type_ir;

use rustc_data_structures::fx::FxHashMap;
use rustc_lint::LintStore;
use rustc_session::Session;

use crate::bodies::{NESTING_LIMIT, constructed, deepest, fn_item_value, levels, literal_or_const, parameter, parameter_of, parameters_match, receiver_and_arguments, repeatable};
use crate::definitions::{associated_trait, helper_arguments, impl_owner, item_path, path, paths, resolve};
use crate::gate::Gate;
use crate::origins::{derived_impl, entry, expanded_externally, exported, generated, in_test, workspace_def};
use crate::places::{Access, Place, access, accessed_field, alternatives, pattern_fields, pattern_variant, place};
use crate::renderings::{FormatArgsCollector, Recorded, Renderings, displayed};
use crate::report::{emit, suggest};
use crate::shared::Shared;
use crate::types::{awaited_output, called_once, collects_vec, fn_once_outputs, is_error, is_text, pointee, result_parts, signature, uses_global_allocator};

// --- [COMPOSITION] ---------------------------------------------------------------------

macro_rules! lint {
    (= $value:expr) => { $value };
    (=) => { ::core::default::Default::default() };
    (@ $context:lifetime [$($life:tt)*] |$tcx:pat_param, $shared:pat_param| { $($prelude:tt)* } { $($field:ident: $held:ty $(= $value:expr)?),+ $(,)? }) => {
        pub(crate) struct Pass $($life)* { $($field: $held),+ }
        impl $($life)* Pass $($life)* {
            pub(crate) fn new($tcx: ::rustc_middle::ty::TyCtxt<$context>, $shared: &$crate::Shared) -> Self { $($prelude)* Self { $($field: lint!(= $($value)?)),+ } }
        }
    };
    (|$tcx:pat_param, $shared:pat_param| $({ $($prelude:tt)+ })? Pass<$life:lifetime> { $($state:tt)+ }; $($lints:tt)+) => {
        lint!(Pass<'_>; $($lints)+);
        lint!(@ $life [<$life>] |$tcx, $shared| { $($($prelude)+)? } { $($state)+ });
    };
    (|$tcx:pat_param, $shared:pat_param| $({ $($prelude:tt)+ })? Pass { $($state:tt)+ }; $($lints:tt)+) => {
        lint!(Pass; $($lints)+);
        lint!(@ '_ [] |$tcx, $shared| { $($($prelude)+)? } { $($state)+ });
    };
    ($pass:ty; $($visibility:vis $lint:ident: $description:literal),+ $(,)?) => {
        $(::rustc_lint::declare_lint! { $visibility $lint, Warn, $description })+
        ::rustc_lint::impl_lint_pass!($pass => [$($lint),+]);
    };
    ($($lints:tt)+) => {
        lint!(Pass; $($lints)+);
        pub(crate) struct Pass;
        impl Pass { pub(crate) const fn new(_: ::rustc_middle::ty::TyCtxt<'_>, _: &$crate::Shared) -> Self { Self } }
    };
}

macro_rules! rules {
    ($(mod $rule:ident;)+) => {
        $(mod $rule;)+

        pub(crate) fn register(store: &mut ::rustc_lint::LintStore, shared: &$crate::Shared) {
            $(
                store.register_lints(&$rule::Pass::lint_vec());
                store.register_late_lint_pass(Box::new({
                    let shared = shared.clone();
                    move |tcx: ::rustc_middle::ty::TyCtxt<'_>| Box::new($rule::Pass::new(tcx, &shared))
                }));
            )+
        }
    };
}

dylint_linting::dylint_library!();

mod bodies;
mod concurrency;
mod definitions;
mod duplication;
mod errors;
mod expressions;
mod gate;
mod interior_mutability;
mod items;
mod macros;
mod manual;
mod origins;
mod patterns;
mod places;
mod renderings;
mod report;
mod representation;
mod shared;
mod template;
mod types;

#[expect(unsafe_code, reason = "dylint-driver loads register_lints by its unmangled symbol")]
#[unsafe(no_mangle)]
pub extern "Rust" fn register_lints(session: &Session, store: &mut LintStore) {
    let shared = Shared::new(session);
    let storage = shared.format_args.clone();
    store.register_early_lint_pass(Box::new(move || Box::new(FormatArgsCollector { format_args: FxHashMap::default(), storage: storage.clone() })));
    [
        concurrency::register,
        duplication::register,
        errors::register,
        expressions::register,
        interior_mutability::register,
        items::register,
        macros::register,
        manual::register,
        patterns::register,
        representation::register,
    ]
    .into_iter()
    .for_each(|register| register(store, &shared));
}
