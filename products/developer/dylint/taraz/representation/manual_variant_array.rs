use clippy_utils::get_parent_expr;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _};
use clippy_utils::ty::is_copy;
use rustc_crate_store::ExternCrate;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, Mutability};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{self, TyCtxt, VariantDef};

use super::fieldless_local_enum;
use crate::{Shared, derived_impl, emit, expanded_externally, generated, paths};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    variants: FxHashSet<DefId>,
}

lint!(Pass; MANUAL_VARIANT_ARRAY: "borrowed slices listing every variant of a fieldless local `Copy` enum in declaration order");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self { variants: paths(tcx, PathNS::Type, &["strum::VariantArray"]).into_iter().filter(|array| tcx.extern_crate(array.krate).is_some_and(ExternCrate::is_direct)).collect() }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let slice = |source| matches!(typeck.expr_ty_adjusted(source).kind(), ty::Ref(_, target, Mutability::Not) if target.is_slice());
        if let ExprKind::Array(elements @ [first, ..]) = expr.kind
            && !self.variants.is_empty()
            && let held = typeck.expr_ty(first)
            && (slice(expr) || get_parent_expr(cx, expr).is_some_and(|parent| matches!(parent.kind, ExprKind::AddrOf(_, Mutability::Not, inner) if inner.hir_id == expr.hir_id) && slice(parent)))
            && let Some(keyed) = fieldless_local_enum(held)
            && is_copy(cx, held)
            && !expanded_externally(cx, expr.span)
            && elements.iter().map(|element| element.res(typeck).opt_def_id()).eq(keyed.variants().iter().map(VariantDef::ctor_def_id))
            && !generated(cx, expr.hir_id)
            && self.variants.iter().all(|&array| cx.tcx.non_blanket_impls_for_ty(array, held).all(|implementation| derived_impl(cx.tcx, implementation)))
        {
            let name = with_forced_trimmed_paths!(held.to_string());
            emit(cx, MANUAL_VARIANT_ARRAY, expr.hir_id, expr.span, format!("borrowed slice lists every variant of `{name}` in declaration order"), |diag| {
                diag.help(format!("read `<{name} as strum::VariantArray>::VARIANTS`; add `#[derive(strum::VariantArray)]` where the trait is absent"));
            });
        }
    }
}
