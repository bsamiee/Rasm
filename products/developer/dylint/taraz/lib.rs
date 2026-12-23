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
extern crate rustc_index;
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

use core::cell::LazyCell;
use std::env::{self, VarError};
use std::rc::Rc;

use cargo_metadata::MetadataCommand;
use cargo_metadata::semver::Comparator;
use clippy_utils::macros::FormatArgsStorage;
use rustc_attr_ir::RustcVersion;
use rustc_data_structures::fx::FxHashMap;
use rustc_lint::LintStore;
use rustc_session::Session;
use rustc_span::Symbol;

use crate::passes::{LINTS, Passes, Shared};
use crate::renderings::{FormatArgsCollector, Renderings};

// --- [MODULES] -------------------------------------------------------------------------

#[macro_use]
mod passes;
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
mod template;
mod types;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

dylint_linting::dylint_library!();

#[expect(unsafe_code, reason = "dylint-driver loads register_lints by its unmangled symbol")]
#[unsafe(no_mangle)]
pub extern "Rust" fn register_lints(session: &Session, store: &mut LintStore) {
    #[expect(clippy::disallowed_methods, reason = "rustc writes dep-info before a lint pass reads `TyCtxt::env_var_os`, so registration records it, as `dylint_linting` records `DYLINT_TOML`")]
    let tracked = |variable: &str| {
        let value = match env::var(variable) {
            Ok(value) => Some(Symbol::intern(&value)),
            Err(VarError::NotPresent) => None,
            Err(VarError::NotUnicode(value)) => {
                session.dcx().err(format!("`{variable}` holds `{}`, which is not UTF-8, so Cargo cannot track it", value.display()));
                None
            }
        };
        session.env_depinfo.lock().insert((Symbol::intern(variable), value));
        value
    };
    tracked("CARGO_PKG_NAME").into_iter().for_each(|package| _ = tracked(&format!("{}_MODULE_FILES_{}", env!("CARGO_CRATE_NAME").to_uppercase(), package.as_str().replace('-', "_"))));
    let msrv = tracked("CARGO_PKG_RUST_VERSION").filter(|stated| !stated.is_empty()).and_then(|stated| {
        let comparator = stated.as_str().parse::<Comparator>().inspect_err(|error| _ = session.dcx().err(format!("could not read Cargo's declared Rust version `{stated}`: {error}"))).ok()?;
        Some(RustcVersion { major: comparator.major.try_into().ok()?, minor: comparator.minor.unwrap_or_default().try_into().ok()?, patch: comparator.patch.unwrap_or_default().try_into().ok()? })
    });

    let format_args = FormatArgsStorage::default();
    let storage = format_args.clone();
    store.register_early_lint_pass(Box::new(move || Box::new(FormatArgsCollector { format_args: FxHashMap::default(), storage: storage.clone() })));
    store.register_lints(&LINTS);
    store.register_late_lint_pass(Box::new(move |tcx| {
        let shared = Shared {
            skippable: tcx.skippable_lints(()),
            msrv,
            format_args: format_args.clone(),
            renderings: Renderings::default(),
            bodies: Rc::default(),
            metadata: Rc::new(LazyCell::new(|| MetadataCommand::new().no_deps().exec())),
        };
        Box::new(Passes::new(tcx, &shared))
    }));
}
