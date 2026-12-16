use core::ops::ControlFlow;

use clippy_utils::macros::{macro_backtrace, matching_root_macro_call};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::walk_span_to_context;
use clippy_utils::sugg::Sugg;
use clippy_utils::ty::implements_trait;
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{expr_or_init, fn_def_id, sym};
use rustc_attr_ir::lang_items::LangItem;
use rustc_errors::Applicability;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::Ty;

use crate::{Recorded, Renderings, associated_trait, emit, is_text, suggest};

// --- [MODELS] --------------------------------------------------------------------------

enum Rendering<'tcx> {
    Interpolated,
    Formatted,
    Converted { receiver: &'tcx Expr<'tcx>, typed: Option<Ty<'tcx>> },
}

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    recorded: Recorded = Recorded::new(tcx),
    renderings: Renderings = shared.renderings.clone(),
}; FORMATTED_TRACING_VALUE: "tracing events and spans recording values rendered to text in place of typed fields");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let Some((field, call, _)) = self.recorded.field(cx, expr)
            && let typeck = cx.typeck_results()
            && let value = expr_or_init(cx, field)
            && let value_type = typeck.expr_ty(value)
            && let Some(rendering) = match value.kind {
                _ if value_type.is_lang_item(cx, LangItem::FormatArguments)
                    && for_each_expr_without_closures(
                        value,
                        |part| {
                            if typeck.expr_ty(part).is_lang_item(cx, LangItem::FormatArgument) { ControlFlow::Break(()) } else { ControlFlow::Continue(()) }
                        },
                    )
                    .is_some() =>
                    Some(if macro_backtrace(value.span).next().is_some_and(|format| format.span.ctxt() == call.ctxt()) { Rendering::Formatted } else { Rendering::Interpolated }),
                _ if !is_text(cx, value_type) => None,
                _ if matching_root_macro_call(cx, value.span, sym::format_macro).is_some() => Some(Rendering::Formatted),
                ExprKind::MethodCall(_, receiver, [], _) | ExprKind::Call(_, [receiver])
                    if fn_def_id(cx, value).and_then(|method| associated_trait(cx.tcx, method)).is_diag_item(cx, sym::ToString)
                        && let converted = typeck.expr_ty(receiver)
                        && !is_text(cx, converted)
                        && let typed = self.recorded.value.iter().any(|&traced| implements_trait(cx, converted, traced, &[])).then_some(converted)
                        && (typed.is_some() || cx.tcx.get_diagnostic_item(sym::Display).is_some_and(|display| implements_trait(cx, converted, display, &[]))) =>
                    Some(Rendering::Converted { receiver, typed }),
                _ => None,
            }
        {
            let span = walk_span_to_context(value.span, call.ctxt()).unwrap_or(call);
            let message = match rendering {
                Rendering::Interpolated => "tracing message interpolates values into text",
                Rendering::Formatted | Rendering::Converted { .. } => "tracing field records a value rendered to text",
            };
            let mut applicability = Applicability::MaybeIncorrect;
            let rewrite = match rendering {
                Rendering::Converted { receiver, typed } if value.hir_id == field.hir_id => {
                    let source = Sugg::hir_with_context(cx, receiver, call.ctxt(), "..", &mut applicability);
                    let help = typed.map_or_else(|| String::from("record the value through its `Display` impl"), |converted| format!("record the `{converted}` as a typed field"));
                    let replacement = match (typed, expr.kind) {
                        (Some(_), ExprKind::Cast(..)) => source.to_string(),
                        (Some(_), _) => source.addr().to_string(),
                        (None, ExprKind::Cast(..)) => format!("%{source}"),
                        (None, _) => format!("tracing::field::display({})", source.addr()),
                    };
                    Some((help, replacement))
                }
                Rendering::Interpolated | Rendering::Formatted | Rendering::Converted { .. } => None,
            };
            let recorded = match expr.kind {
                ExprKind::Cast(..) => "record the value as a field: bare for `tracing::Value`, `%value` for `Display`, `?value` for `Debug`",
                _ => "pass `Span::record` a `tracing::Value`, `tracing::field::display(value)`, or `tracing::field::debug(value)`",
            };
            emit(cx, FORMATTED_TRACING_VALUE, expr.hir_id, span, message, |diag| {
                matches!(rendering, Rendering::Formatted).then_some(value.hir_id).into_iter().for_each(|source| self.renderings.record(cx, source));
                match (rendering, rewrite) {
                    (Rendering::Interpolated, _) => _ = diag.help("move each value out of the message into a field: bare for `tracing::Value`, `%value` for `Display`, `?value` for `Debug`"),
                    (Rendering::Formatted | Rendering::Converted { .. }, Some((help, replacement))) => suggest(cx, value.hir_id, diag, span, help, replacement, applicability),
                    (Rendering::Formatted | Rendering::Converted { .. }, None) => _ = diag.help(recorded),
                }
            });
        }
    }
}
