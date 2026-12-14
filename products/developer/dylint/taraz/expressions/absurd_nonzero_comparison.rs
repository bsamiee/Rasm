use clippy_utils::comparisons::{Rel, normalize_comparison};
use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::eager_or_lazy::switch_to_eager_eval;
use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet;
use clippy_utils::{fn_def_id, sym};
use rustc_errors::Applicability;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, TyCtxt};

use crate::{Shared, associated_trait, emit, expanded_externally, path, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    get: Option<DefId>,
}

lint!(Pass; ABSURD_NONZERO_COMPARISON: "comparisons of a `NonZero` value with `0` or `1` that the type decides");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self { Self { get: path(tcx, PathNS::Value, "core::num::NonZero::get") } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let ExprKind::Binary(operator, left, right) = expr.kind
            && !expanded_externally(cx, expr.span)
            && let Some((relation, lower, upper)) = normalize_comparison(operator.node, left, right)
        {
            let typeck = cx.typeck_results();
            let read = |operand: &'tcx Expr<'tcx>| match operand.kind {
                ExprKind::MethodCall(_, receiver, [], _) | ExprKind::Call(_, [receiver])
                    if fn_def_id(cx, operand).is_some_and(|called| Some(called) == self.get || matches!(associated_trait(cx.tcx, called).opt_diag_name(cx), Some(sym::From | sym::Into)))
                        && typeck.expr_ty(receiver).peel_refs().is_diag_item(cx, sym::NonZero)
                        && typeck.expr_ty(operand).is_integral() =>
                    Some(receiver),
                _ => None,
            };
            let fixed = read(lower).map(|receiver| (receiver, upper, true)).or_else(|| read(upper).map(|receiver| (receiver, lower, false))).and_then(|(receiver, bound, below)| {
                let unsigned = matches!(typeck.expr_ty(bound).kind(), ty::Uint(_));
                (match (relation, ConstEvalCtxt::new(cx).eval(bound), below) {
                    (Rel::Eq, Some(Constant::Int(0)), _) => Some(false),
                    (Rel::Ne, Some(Constant::Int(0)), _) => Some(true),
                    (Rel::Lt, Some(Constant::Int(0)), false) | (Rel::Le, Some(Constant::Int(1)), false) if unsigned => Some(true),
                    (Rel::Lt, Some(Constant::Int(1)), true) | (Rel::Le, Some(Constant::Int(0)), true) if unsigned => Some(false),
                    _ => None,
                })
                .map(|fixed| (receiver, fixed))
            });
            if let Some((receiver, fixed)) = fixed {
                let nonzero = typeck.expr_ty_adjusted(receiver).peel_refs();
                emit(cx, ABSURD_NONZERO_COMPARISON, expr.hir_id, expr.span, format!("`{}` is always `{fixed}`, `{nonzero}` holds no zero", snippet(cx, expr.span, "..")), |diag| {
                    if switch_to_eager_eval(cx, receiver) {
                        suggest(cx, expr.hir_id, diag, expr.span, format!("replace the comparison with `{fixed}`"), fixed.to_string(), Applicability::MachineApplicable);
                    } else {
                        diag.help(format!("retain operand evaluation and replace comparison with `{fixed}`"));
                    }
                });
            }
        }
    }
}
