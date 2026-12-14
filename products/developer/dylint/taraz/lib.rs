#![feature(const_trait_impl, default_field_values, deref_patterns, iter_next_chunk, rustc_private, try_blocks)]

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

use rustc_lint::LintStore;
use rustc_session::Session;

use crate::bodies::{constructed, fn_item_value, literal_or_const, parameter, parameter_of, parameters_match, repeatable};
use crate::definitions::{associated_trait, impl_owner, item_path, path, paths, resolve};
use crate::gate::Gate;
use crate::origins::{derived_impl, entry, expanded_externally, exported, generated, in_test, workspace_def};
use crate::places::{Access, Place, access, accessed_field, pattern_fields, place};
use crate::renderings::{Recorded, Renderings};
use crate::report::{emit, suggest};
use crate::shared::Shared;
use crate::types::{awaited_output, bounds_of, collects_vec, is_error, is_text, iterator_method, pointee, result_parts, signature, uses_global_allocator};

// --- [COMPOSITION] ---------------------------------------------------------------------

macro_rules! lint {
    (|$tcx:pat_param, $shared:pat_param| $({ $($prelude:tt)+ })? Pass<$life:lifetime> { $($field:ident: $held:ty = $value:expr),+ $(,)? }; $($lints:tt)+) => {
        lint!(Pass<'_>; $($lints)+);
        pub(crate) struct Pass<$life> { $($field: $held),+ }
        impl<$life> Pass<$life> {
            pub(crate) fn new($tcx: ::rustc_middle::ty::TyCtxt<$life>, $shared: &$crate::Shared) -> Self { $($($prelude)+)? Self { $($field: $value),+ } }
        }
    };
    (|$tcx:pat_param, $shared:pat_param| $({ $($prelude:tt)+ })? Pass { $($field:ident: $held:ty = $value:expr),+ $(,)? }; $($lints:tt)+) => {
        lint!(Pass; $($lints)+);
        pub(crate) struct Pass { $($field: $held),+ }
        impl Pass {
            pub(crate) fn new($tcx: ::rustc_middle::ty::TyCtxt<'_>, $shared: &$crate::Shared) -> Self { $($($prelude)+)? Self { $($field: $value),+ } }
        }
    };
    (default $pass:ty; $($lints:tt)+) => {
        lint!($pass; $($lints)+);
        impl $pass { pub(crate) fn new(_: ::rustc_middle::ty::TyCtxt<'_>, _: &$crate::Shared) -> Self { Self::default() } }
    };
    ($pass:ty; $($visibility:vis $lint:ident: $description:literal),+ $(,)?) => {
        $(::rustc_lint::declare_lint! { $visibility $lint, Deny, $description })+
        ::rustc_lint::impl_lint_pass!($pass => [$($lint),+]);
    };
    ($($lints:tt)+) => {
        lint!(Pass; $($lints)+);
        pub(crate) struct Pass;
        impl Pass { pub(crate) const fn new(_: ::rustc_middle::ty::TyCtxt<'_>, _: &$crate::Shared) -> Self { Self } }
    };
}

macro_rules! rules {
    ($($rule:ident),+ $(,)?) => {
        $(pub(crate) mod $rule;)+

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
    renderings::register(store, &shared);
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
