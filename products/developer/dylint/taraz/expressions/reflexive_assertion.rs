use clippy_utils::macros::{find_assert_args, find_assert_eq_args, first_node_macro_backtrace};
use clippy_utils::res::MaybeResPath as _;
use clippy_utils::{is_in_test_function, sym};
use itertools::Either;
use rustc_hir::{BinOpKind, Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;

use crate::{emit, expanded_externally};

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(REFLEXIVE_ASSERTION: "test assertions comparing one ordered primitive binding with itself");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        first_node_macro_backtrace(cx, expr)
            .find(|call| matches!(cx.tcx.get_diagnostic_name(call.def_id), Some(sym::assert_macro | sym::debug_assert_macro | sym::assert_eq_macro | sym::debug_assert_eq_macro)))
            .filter(|call| !expanded_externally(cx, call.span) && is_in_test_function(cx.tcx, expr.hir_id))
            .and_then(|call| match cx.tcx.get_diagnostic_name(call.def_id) {
                Some(sym::assert_eq_macro | sym::debug_assert_eq_macro) => find_assert_eq_args(cx, expr, call.expn).map(|(left, right, _)| (call, Either::Left((left, right)))),
                _ => find_assert_args(cx, expr, call.expn).map(|(condition, _)| (call, Either::Right(condition))),
            })
            .and_then(|(call, compared)| match compared.map_right(|condition| condition.peel_drop_temps().kind) {
                Either::Left((left, right)) => Some((call, left, right)),
                Either::Right(ExprKind::Binary(op, left, right)) if matches!(op.node, BinOpKind::Eq | BinOpKind::Le | BinOpKind::Ge) => Some((call, left, right)),
                Either::Right(_) => None,
            })
            .filter(|&(_, left, right)| {
                left.res_local_id().is_some_and(|local| right.res_local_id() == Some(local))
                    && matches!(cx.typeck_results().expr_ty(left).peel_refs().kind(), ty::Bool | ty::Char | ty::Int(_) | ty::Uint(_) | ty::Str)
            })
            .into_iter()
            .for_each(|(assertion, ..)| {
                emit(cx, REFLEXIVE_ASSERTION, expr.hir_id, assertion.span, "test assertion compares the same primitive binding on both sides", |diag| {
                    diag.help("compare the result with an expected value from the operation's contract or assert an independent property");
                });
            });
    }
}
