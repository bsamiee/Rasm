use clippy_utils::source::snippet_opt;
use rustc_hir::{GenericBound, Item, ItemKind, OpaqueTyOrigin};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{self, GenericArg};

use crate::{emit, expanded_externally};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(TYPE_ALIAS: "aliases renaming a known type or trait bound that callers can write directly");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx Item<'tcx>) {
        let tcx = cx.tcx;
        let target = || match item.kind {
            ItemKind::TyAlias(alias, ..) => {
                let held = tcx.type_of(item.owner_id).instantiate_identity().skip_normalization();
                let defines_opaque = held.walk().filter_map(GenericArg::as_type).any(|written| {
                    matches!(*written.kind(), ty::Alias(_, ty::AliasTy { kind: ty::Opaque { def_id }, .. })
                        if def_id.as_local().is_some_and(|defined| matches!(tcx.local_opaque_ty_origin(defined), OpaqueTyOrigin::TyAlias { parent, .. } if parent == item.owner_id.def_id)))
                });
                (!defines_opaque).then(|| (alias, with_forced_trimmed_paths!(held.to_string())))
            }
            ItemKind::TraitAlias(_, alias, generics, [GenericBound::Trait(bound)]) if generics.predicates.is_empty() => snippet_opt(cx, bound.span).map(|target| (alias, target)),
            _ => None,
        };
        if !expanded_externally(cx, item.span)
            && let Some((alias, target)) = target()
        {
            emit(cx, TYPE_ALIAS, item.hir_id(), item.span, format!("`{alias}` renames `{target}`"), |diag| {
                diag.help(format!("write `{target}` at each use and delete `{alias}`"));
            });
        }
    }
}
