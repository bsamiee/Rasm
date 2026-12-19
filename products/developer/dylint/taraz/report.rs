use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::is_from_proc_macro;
use clippy_utils::macros::macro_backtrace;
use itertools::Itertools as _;
use rustc_errors::{Applicability, Diag, DiagMessage, MultiSpan};
use rustc_hir::{HirId, Node};
use rustc_lint::{LateContext, Lint};
use rustc_span::{MacroKind, Span};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
pub(crate) fn emit(cx: &LateContext<'_>, lint: &'static Lint, node: HirId, span: impl Into<MultiSpan>, message: impl Into<DiagMessage>, decorate: impl FnOnce(&mut Diag<'_>)) {
    span_lint_hir_and_then(cx, lint, node, span, message, |diag| {
        decorate(diag);
        _ = diag.help(format!(
            "for further information visit {}/blob/{}@{}/{}/{}.md",
            env!("CARGO_PKG_REPOSITORY"),
            env!("CARGO_CRATE_NAME"),
            env!("CARGO_PKG_VERSION"),
            file!().split(['/', '\\']).dropping_back(1).chain(["rules"]).format("/"),
            lint.name_lower(),
        ));
    });
}

pub(crate) fn suggest<M, R>(cx: &LateContext<'_>, node: HirId, diag: &mut Diag<'_>, span: Span, help: M, replacement: R, applicability: Applicability)
where
    M: Into<DiagMessage>,
    R: ToString,
{
    if span.from_expansion()
        || match cx.tcx.hir_node(node) {
            Node::Expr(expr) if expr.span.from_expansion() => !macro_backtrace(expr.span).any(|call| call.kind == MacroKind::Bang && call.span.with_parent(None) == span.with_parent(None)),
            Node::Expr(expr) => is_from_proc_macro(cx, expr),
            Node::Pat(pat) => is_from_proc_macro(cx, pat),
            _ => false,
        }
    {
        diag.span_help(span, help);
    } else {
        diag.span_suggestion(span, help, replacement, applicability);
    }
}
