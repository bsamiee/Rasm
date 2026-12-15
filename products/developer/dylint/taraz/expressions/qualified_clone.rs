use clippy_utils::res::MaybeDef as _;
use clippy_utils::sugg::Sugg;
use clippy_utils::ty::get_adt_inherent_method;
use clippy_utils::{fn_def_id, sym};
use rustc_attr_ir::LangItem;
use rustc_errors::Applicability;
use rustc_hir::{BorrowKind, Expr, ExprKind, Mutability};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;

use crate::{emit, expanded_externally, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(QUALIFIED_CLONE: "`Clone::clone` called through a type or trait path on a shared borrow of its receiver, which method syntax resolves to the same impl");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        if let ExprKind::Call(Expr { kind: ExprKind::Path(_), .. }, [argument]) = expr.kind
            && fn_def_id(cx, expr).is_some_and(|called| called.is_lang_item(cx, LangItem::CloneFn))
            && !expanded_externally(cx, expr.span)
            && typeck.expr_adjustments(argument).last().is_none_or(|reborrow| reborrow.target == typeck.expr_ty(argument))
            && let receiver = match argument.kind {
                ExprKind::AddrOf(BorrowKind::Ref, Mutability::Not, inner) => inner,
                _ => argument,
            }
            && let cloned = typeck.expr_ty(expr)
            && !cloned.is_ref()
            && typeck.expr_ty(argument).builtin_deref(true).is_some_and(|pointee| pointee == cloned)
            && get_adt_inherent_method(cx, cloned, sym::clone).is_none()
            && !matches!(cloned.kind(), ty::Dynamic(..))
        {
            let mut applicability = Applicability::MachineApplicable;
            let method = format!("{}.clone()", Sugg::hir_with_context(cx, receiver, expr.span.ctxt(), "..", &mut applicability).maybe_paren());
            emit(cx, QUALIFIED_CLONE, expr.hir_id, expr.span, format!("`{cloned}` clones through a qualified path"), |diag| {
                suggest(cx, expr.hir_id, diag, expr.span, "call `clone` on the receiver", &method, applicability);
            });
        }
    }
}
