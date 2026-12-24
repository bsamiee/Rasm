use core::iter;
use std::sync::LazyLock;

use cargo_metadata::{Metadata, MetadataCommand};
use clippy_utils::macros::macro_backtrace;
use clippy_utils::paths::PathNS;
use clippy_utils::{is_entrypoint_fn, is_in_cfg_test, is_in_test_function, sym};
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::HirId;
use rustc_hir::def_id::{CRATE_DEF_ID, DefId, LocalDefId};
use rustc_lint::LateContext;
use rustc_middle::ty::TyCtxt;
use rustc_span::{ExpnKind, FileName, MacroKind, RemapPathScopeComponents, Span};

use crate::definitions::paths;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) static METADATA: LazyLock<cargo_metadata::Result<Metadata>> = LazyLock::new(|| MetadataCommand::new().no_deps().exec());

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ITEMS]

pub(crate) fn entry(cx: &LateContext<'_>, item: LocalDefId) -> bool {
    is_entrypoint_fn(cx, item.to_def_id()) || cx.tcx.sess.is_test_crate() && cx.tcx.local_parent(item) == CRATE_DEF_ID && cx.tcx.item_name(item) == sym::main
}

pub(crate) fn exported(cx: &LateContext<'_>, item: LocalDefId) -> bool { cx.tcx.entry_fn(()).is_none() && cx.effective_visibilities.is_exported(item) }

pub(crate) fn workspace_def(cx: &LateContext<'_>, item: DefId) -> bool {
    let source_map = cx.tcx.sess.source_map();
    item.is_local()
        || matches!(source_map.span_to_filename(cx.tcx.def_span(item)), FileName::Real(file)
            if file.embeddable_name(RemapPathScopeComponents::DIAGNOSTICS).1.starts_with(source_map.working_dir().path(RemapPathScopeComponents::DIAGNOSTICS)))
}

// --- [MACRO_EXPANSIONS]

pub(crate) fn assertions(tcx: TyCtxt<'_>) -> FxHashSet<DefId> {
    [sym::assert_macro, sym::assert_eq_macro, sym::assert_ne_macro, sym::debug_assert_macro, sym::debug_assert_eq_macro, sym::debug_assert_ne_macro]
        .into_iter()
        .filter_map(|name| tcx.get_diagnostic_item(name))
        .chain(paths(tcx, PathNS::Macro, &["core::assert_matches", "core::debug_assert_matches"]))
        .collect()
}

pub(crate) fn derived_impl(tcx: TyCtxt<'_>, implementation: DefId) -> bool { tcx.is_automatically_derived(implementation) && derived(tcx, implementation) }

pub(crate) fn expanded_externally(cx: &LateContext<'_>, span: Span) -> bool {
    span.macro_backtrace().any(|expansion| !matches!(expansion.kind, ExpnKind::Macro(MacroKind::Bang, _)) || !expansion.macro_def_id.is_some_and(|written| workspace_def(cx, written)))
}

pub(crate) fn generated(cx: &LateContext<'_>, node: HirId) -> bool {
    iter::once(node.owner)
        .chain(cx.tcx.hir_parent_owner_iter(node).map(|(owner, _)| owner))
        .any(|owner| derived(cx.tcx, owner.to_def_id()) || macro_backtrace(cx.tcx.def_span(owner)).any(|call| call.kind == MacroKind::Attr))
}

fn derived(tcx: TyCtxt<'_>, item: DefId) -> bool {
    matches!(tcx.expn_that_defined(item).expn_data().kind, ExpnKind::Macro(MacroKind::Derive, _)) || macro_backtrace(tcx.def_span(item)).any(|call| call.kind == MacroKind::Derive)
}

// --- [TEST_CONTEXTS]

pub(crate) fn cargo_test_target(tcx: TyCtxt<'_>) -> bool { tcx.sess.opts.test && tcx.env_var_os(std::ffi::OsStr::new("CARGO_TARGET_TMPDIR")).is_some() }

pub(crate) fn in_test(tcx: TyCtxt<'_>, node: HirId) -> bool { is_in_test_function(tcx, node) || is_in_cfg_test(tcx, node) }
