use core::cell::LazyCell;
use core::mem;

use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::source::snippet;
use clippy_utils::ty::ty_from_hir_ty;
use itertools::Itertools as _;
use rustc_data_structures::fx::FxIndexMap;
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{AmbigArg, Item, ItemKind, Ty, TyKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_span::Span;

use crate::{expanded_externally, exported};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct Pass {
    traits: Vec<LocalDefId>,
    objects: FxIndexMap<LocalDefId, Vec<Span>>,
}

lint!(default Pass; SINGLE_IMPL_TRAIT: "crate-private traits with one implementor");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx Item<'tcx>) {
        if let ItemKind::Trait { .. } = item.kind
            && !expanded_externally(cx, item.span)
            && !exported(cx, item.owner_id.def_id)
            && !cx.tcx.associated_item_def_ids(item.owner_id).is_empty()
        {
            self.traits.push(item.owner_id.def_id);
        }
    }

    fn check_ty(&mut self, cx: &LateContext<'tcx>, hir_ty: &'tcx Ty<'tcx, AmbigArg>) {
        if let TyKind::TraitObject(..) = hir_ty.kind
            && let ty::Dynamic(bounds, ..) = ty_from_hir_ty(cx, hir_ty.as_unambig_ty()).kind()
            && let Some(principal) = bounds.principal_def_id().and_then(DefId::as_local)
        {
            self.objects.entry(principal).or_default().push(hir_ty.span);
        }
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let tcx = cx.tcx;
        let singles = mem::take(&mut self.traits).into_iter().filter_map(|declared| match tcx.local_trait_impls(declared) {
            [single] if tcx.impl_polarity(*single) == ty::ImplPolarity::Positive && !(tcx.generics_of(*single).requires_monomorphization(tcx) && self.objects.contains_key(&declared)) =>
                Some((declared, *single)),
            [] | [_] | [_, _, ..] => None,
        });
        let bounding = LazyCell::new(|| {
            tcx.hir_crate_items(())
                .owners()
                .filter(|&owner| tcx.def_kind(owner).has_generics())
                .flat_map(|owner| tcx.explicit_clauses_of(owner).clauses.iter().filter_map(|(clause, _)| clause.as_trait_clause()).map(move |bound| (owner.to_def_id(), bound.def_id())))
                .filter(|&(owner, bounded)| owner != bounded && tcx.opt_parent(owner) != Some(bounded))
                .unique()
                .map(|(_, bounded)| bounded)
                .counts()
        });
        singles
            .map(|(declared, single)| (declared, tcx.type_of(single).instantiate_identity().skip_normalization(), single))
            .filter(|(_, implementor, _)| match implementor.kind() {
                ty::Param(_) => true,
                ty::Adt(adt, _) => adt.did().is_local(),
                _ => false,
            })
            .for_each(|(declared, implementor, single)| {
                let name = tcx.def_path_str(declared);
                let bound = match implementor.kind() {
                    ty::Param(param) => tcx
                        .hir_get_generics(single)
                        .zip(tcx.generics_of(single).type_param(*param, tcx).def_id.as_local())
                        .map(|(generics, param)| generics.bounds_for_param(param).flat_map(|predicate| predicate.bounds).map(|bound| snippet(cx, bound.span(), "..")).join(" + "))
                        .filter(|bound| !bound.is_empty()),
                    _ => None,
                };
                span_lint_hir_and_then(
                    cx,
                    SINGLE_IMPL_TRAIT,
                    tcx.local_def_id_to_hir_id(declared),
                    tcx.def_span(declared),
                    with_forced_trimmed_paths!(format!("trait `{name}` is implemented only for `{implementor}`")),
                    |diag| {
                        self.objects
                            .get(&declared)
                            .map(|objects| objects.iter().copied().filter(|&object| !expanded_externally(cx, object)).collect::<Vec<_>>())
                            .filter(|objects| !objects.is_empty())
                            .into_iter()
                            .fold(diag, |diag, objects| diag.span_note(objects, with_forced_trimmed_paths!(format!("`dyn {name}` always holds `{implementor}`"))))
                            .help(match (bound, implementor.kind()) {
                                (None, ty::Param(_)) => format!("replace `{name}` with generic functions over `{implementor}`"),
                                (None, _) => with_forced_trimmed_paths!(format!("replace `{name}` with an inherent `impl {implementor}` block")),
                                (Some(bound), _) if bounding.get(&declared.to_def_id()).is_some_and(|&sites| sites > 1) =>
                                    format!("replace `{name}` with the `{bound}` bound at each site and its methods with generic functions over it"),
                                (Some(bound), _) => format!("replace `{name}` with the `{bound}` bound and retain behavior in generic functions"),
                            });
                    },
                );
            });
    }
}
