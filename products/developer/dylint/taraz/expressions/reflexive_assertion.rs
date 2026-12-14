use clippy_utils::macros::{find_assert_args, find_assert_eq_args, first_node_macro_backtrace};
use clippy_utils::{is_in_test_function, sym};
use rustc_hir::def::Res;
use rustc_hir::{BinOpKind, Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;

use crate::{emit, expanded_externally};

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(REFLEXIVE_ASSERTION: "test assertions comparing one ordered primitive binding with itself");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let call = first_node_macro_backtrace(cx, expr)
            .find(|call| matches!(cx.tcx.get_diagnostic_name(call.def_id), Some(sym::assert_macro | sym::debug_assert_macro | sym::assert_eq_macro | sym::debug_assert_eq_macro)))
            .filter(|call| !expanded_externally(cx, call.span) && is_in_test_function(cx.tcx, expr.hir_id));
        let compared = call.and_then(|call| {
            match cx.tcx.get_diagnostic_name(call.def_id) {
                Some(sym::assert_eq_macro | sym::debug_assert_eq_macro) => find_assert_eq_args(cx, expr, call.expn).map(|(left, right, _)| (left, right)),
                Some(sym::assert_macro | sym::debug_assert_macro) => find_assert_args(cx, expr, call.expn).and_then(|(condition, _)| match condition.peel_drop_temps().kind {
                    ExprKind::Binary(op, left, right) if matches!(op.node, BinOpKind::Eq | BinOpKind::Le | BinOpKind::Ge) => Some((left, right)),
                    _ => None,
                }),
                _ => None,
            }
            .map(|(left, right)| (call, left, right))
        });
        let binding = |operand: &Expr<'_>| match &operand.kind {
            ExprKind::Path(path) => match cx.qpath_res(path, operand.hir_id) {
                Res::Local(local) => Some(local),
                _ => None,
            },
            _ => None,
        };
        if let Some((assertion, left, right)) = compared
            && binding(left).is_some_and(|local| binding(right) == Some(local))
            && matches!(cx.typeck_results().expr_ty(left).peel_refs().kind(), ty::Bool | ty::Char | ty::Int(_) | ty::Uint(_) | ty::Str)
        {
            emit(cx, REFLEXIVE_ASSERTION, expr.hir_id, assertion.span, "test assertion compares the same primitive binding on both sides", |diag| {
                diag.help("compare the result with an expected value from the operation's contract or assert an independent property");
            });
        }
    }
}
