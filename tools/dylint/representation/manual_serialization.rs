use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet;
use clippy_utils::ty::same_type_modulo_regions;
use clippy_utils::{expr_or_init, fn_def_id, peel_hir_expr_while, sym};
use rustc_data_structures::fx::FxHashSet;
use rustc_errors::Diag;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, MatchSource};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, TyCtxt};
use rustc_middle::ty::print::with_forced_trimmed_paths;

use crate::{expanded_externally, impl_owner, item_path, path, paths, result_parts, signature};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    serialize: Option<DefId>,
    serializers: FxHashSet<DefId>,
}

lint!(Pass; MANUAL_SERIALIZATION: "serialized text passed to a constructor with a counterpart that serializes the value itself");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>) -> Self { Self { serialize: path(tcx, PathNS::Type, "serde::ser::Serialize"), serializers: paths(tcx, PathNS::Value, &["serde_json::to_string"]) } }

    fn counterpart(&self, cx: &LateContext<'_>, wrapper: DefId) -> Option<DefId> {
        let tcx = cx.tcx;
        let (serialize, output) = (self.serialize?, signature(tcx, wrapper).output());
        let owner = tcx.inherent_impl_of_assoc(wrapper).and_then(|_| impl_owner(tcx, wrapper)?.ty_adt_def())?;
        tcx.inherent_impls(owner.did())
            .iter()
            .flat_map(|&implementation| tcx.associated_items(implementation).in_definition_order())
            .filter(|item| item.is_fn() && item.def_id != wrapper)
            .map(|item| item.def_id)
            .find(|&candidate| {
                let returned = signature(tcx, candidate).output();
                tcx.clauses_of(candidate).clauses.iter().filter_map(|(clause, _)| clause.as_trait_clause()).any(|bound| bound.def_id() == serialize && matches!(bound.self_ty().skip_binder().kind(), ty::Param(_)))
                    && (same_type_modulo_regions(returned, output) || result_parts(cx, returned).is_some_and(|(ok, _)| same_type_modulo_regions(ok, output)))
            })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn serialized<'tcx>(cx: &LateContext<'tcx>, argument: &'tcx Expr<'tcx>, serializers: &FxHashSet<DefId>) -> Option<(DefId, &'tcx Expr<'tcx>, &'tcx Expr<'tcx>)> {
            let typeck = cx.typeck_results();
            let value = peel_hir_expr_while(argument, |value| {
                let initialized = expr_or_init(cx, value.peel_borrows());
                match initialized.kind {
                    _ if initialized.hir_id != value.hir_id => Some(initialized),
                    ExprKind::Match(branch, _, MatchSource::TryDesugar(_)) if let ExprKind::Call(_, [tried]) = branch.kind => Some(tried),
                    ExprKind::MethodCall(_, receiver, ..)
                        if let Some(method) = fn_def_id(cx, initialized)
                            && impl_owner(cx.tcx, method).is_diag_item(cx, sym::Result)
                            && matches!(cx.tcx.item_name(method), sym::unwrap | sym::expect | sym::unwrap_or | sym::unwrap_or_default | sym::map_err)
                            && let Some((held, _)) = result_parts(cx, typeck.expr_ty(receiver))
                            && let produced = typeck.expr_ty(initialized)
                            && same_type_modulo_regions(result_parts(cx, produced).map_or(produced, |(ok, _)| ok), held) =>
                        Some(receiver),
                    _ => None,
                }
            });
            match value.kind {
                ExprKind::Call(_, [operand]) => fn_def_id(cx, value).filter(|serializer| serializers.contains(serializer)).map(|serializer| (serializer, value, operand)),
                _ => None,
            }
        }

        if let ExprKind::Call(_, arguments) | ExprKind::MethodCall(_, _, arguments, _) = expr.kind
            && !expanded_externally(cx, expr.span)
            && let Some(wrapper) = fn_def_id(cx, expr)
            && let Some((serializer, serialized, value)) = arguments.iter().find_map(|argument| serialized(cx, argument, &self.serializers))
            && let Some(direct) = self.counterpart(cx, wrapper)
        {
            let returned = signature(cx.tcx, direct).output();
            let retyped = !same_type_modulo_regions(signature(cx.tcx, wrapper).output(), returned);
            let (wrapper, direct, returned) = with_forced_trimmed_paths!((item_path(cx, wrapper), item_path(cx, direct), returned.to_string()));
            let value = snippet(cx, value.span, "..");
            span_lint_hir_and_then(cx, MANUAL_SERIALIZATION, expr.hir_id, expr.span, format!("`{wrapper}` receives text from `{}`", cx.tcx.def_path_str(serializer)), |diag| {
                retyped
                    .then(|| format!("`{direct}` returns `{returned}`"))
                    .into_iter()
                    .fold(diag.span_note(serialized.span, "serialized here").help(format!("pass `{value}` to `{direct}`")), Diag::note);
            });
        }
    }
}
