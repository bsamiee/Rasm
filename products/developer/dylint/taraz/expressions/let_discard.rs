use clippy_utils::ty::implements_trait;
use rustc_attr_ir::lang_items::LangItem;
use rustc_errors::Applicability;
use rustc_hir::{LetStmt, LocalSource, Pat, PatKind};
use rustc_lint::{LateContext, LateLintPass};

use crate::{emit, expanded_externally, result_parts, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(LET_DISCARD: "`let _` statements discarding a value that is not `()`, a future, a `Result`, or a value with a destructor, which `_ =` discards with no binding");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if let LetStmt { pat: Pat { kind: PatKind::Wild, .. }, init: Some(value), els: None, source: LocalSource::Normal, ty, .. } = local
            && !expanded_externally(cx, local.span)
            && let held = cx.typeck_results().expr_ty(value)
            && !held.is_unit()
            && !held.needs_drop(cx.tcx, cx.typing_env())
            && result_parts(cx, held).is_none()
            && cx.tcx.lang_items().get(LangItem::Future).is_none_or(|future| !implements_trait(cx, held, future, &[]))
        {
            let applicability = if ty.is_none() { Applicability::MachineApplicable } else { Applicability::MaybeIncorrect };
            emit(cx, LET_DISCARD, local.hir_id, local.span, "`let _` binds nothing", |diag| {
                suggest(cx, local.hir_id, diag, local.span.until(value.span), "discard the value by assignment to `_`", "_ = ", applicability);
            });
        }
    }
}
