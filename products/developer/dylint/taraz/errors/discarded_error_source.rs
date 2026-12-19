use clippy_utils::res::MaybeDef as _;
use clippy_utils::{fn_def_id, is_from_proc_macro, peel_blocks, sym};
use rustc_attr_ir::lang_items::LangItem;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;

use crate::bodies::{constructed, receiver_and_arguments};
use crate::definitions::impl_owner;
use crate::errors::classification::{UntypedKind, failing, failure_cause, singular, unread, untyped_kind};
use crate::origins::expanded_externally;
use crate::report::emit;
use crate::types::{is_error, result_parts};

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(DISCARDED_ERROR_SOURCE: "`map_err` and `or_else` closures that replace a failure without reading it");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let Some((span, receiver, [handler])) = receiver_and_arguments(expr)
            && !expanded_externally(cx, expr.span)
            && let Some(method) = fn_def_id(cx, expr)
            && let name @ (sym::map_err | sym::or_else) = cx.tcx.item_name(method)
            && impl_owner(cx.tcx, method).is_diag_item(cx, sym::Result)
            && let Some(body) = unread(cx, handler)
            && (name == sym::map_err || fn_def_id(cx, body).ctor_parent(cx).is_lang_item(cx, LangItem::ResultErr))
            && let built = if let (sym::or_else, ExprKind::Call(_, [wrapped])) = (name, body.kind) { peel_blocks(wrapped) } else { body }
            && let Some((_, error)) = result_parts(cx, cx.typeck_results().expr_ty_adjusted(receiver))
            && failing(cx, error)
            && let text = matches!(untyped_kind(cx, error), Some(UntypedKind::Text))
            && !(text && constructed(cx.typeck_results(), built).is_some_and(|(variant, _)| !variant.fields.is_empty()))
            && !((failure_cause(cx, receiver).is_some() || error.ty_adt_def().is_some_and(|adt| !adt.did().is_local()) && singular(cx, error))
                && result_parts(cx, cx.typeck_results().expr_ty(expr)).is_some_and(|(_, translated)| is_error(cx, translated) && untyped_kind(cx, translated).is_none()))
            && !is_from_proc_macro(cx, expr)
        {
            let error = with_forced_trimmed_paths!(error.to_string());
            let help =
                if text { String::from("hold the text or the subject it names as a field the message prints") } else { format!("hold `{error}` as `#[source]` of the error the closure builds") };
            emit(cx, DISCARDED_ERROR_SOURCE, expr.hir_id, span.to(expr.span.shrink_to_hi()), format!("`{name}` replaces `{error}` without reading it"), |diag| _ = diag.help(help));
        }
    }
}
