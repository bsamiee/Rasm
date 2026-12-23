use core::ops::ControlFlow;

use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::{snippet, walk_span_to_context};
use clippy_utils::sugg::{Sugg, make_binop};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{fn_def_id, get_parent_expr, last_path_segment};
use itertools::Itertools as _;
use rustc_ast_pretty::pprust;
use rustc_errors::Applicability;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, std_or_core};
use rustc_middle::ty::adjustment::{Adjust, Adjustment};
use rustc_span::{Span, SyntaxContext};

use super::Form;
use crate::definitions::impl_owner;
use crate::report::{emit, suggest};

// --- [TYPES] ---------------------------------------------------------------------------

struct Site<'site, 'tcx> {
    cx: &'site LateContext<'tcx>,
    form: &'site Form,
    expr: &'tcx Expr<'tcx>,
    holes: &'site [&'tcx Expr<'tcx>],

    ctxt: SyntaxContext,
    applicability: Applicability,
}

impl Site<'_, '_> {
    fn hole(&mut self, named: &str) -> Option<Sugg<'static>> {
        let hole = self.form.rewrite.holes.iter().position(|&(hole, _)| hole == named)?;
        Some(self.written(self.holes[hole].peel_borrows()))
    }

    fn written(&mut self, expr: &Expr<'_>) -> Sugg<'static> {
        let ctxt = walk_span_to_context(expr.span, self.ctxt).map_or_else(|| expr.span.ctxt(), |_| self.ctxt);
        Sugg::hir_with_context(self.cx, expr, ctxt, "..", &mut self.applicability)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn report<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>, span: Span, form: &Form, suffix: &str, holes: &[&'tcx Expr<'tcx>]) {
    let mut site = Site { cx, form, expr, holes, ctxt: span.ctxt(), applicability: form.gate.applicability() };
    let message =
        form.rewrite.message.split(['{', '}']).enumerate().map(|(index, text)| (index % 2 == 1).then(|| site.hole(text)).flatten().map_or_else(|| text.to_owned(), |hole| hole.to_string())).join("");

    let operand = get_parent_expr(cx, expr).is_some_and(|parent| match parent.kind {
        ExprKind::MethodCall(_, receiver, ..) | ExprKind::Field(receiver, _) | ExprKind::Index(receiver, ..) => receiver.hir_id == expr.hir_id,
        ExprKind::Unary(..) | ExprKind::AddrOf(..) | ExprKind::Cast(..) | ExprKind::Binary(..) => true,
        _ => false,
    });
    let replacement = render(&mut site, &form.after, false).map(|after| if operand { after.maybe_paren() } else { after });
    let help = format!("write `{}`{}", form.rewrite.after, form.gate);

    emit(cx, form.rewrite.lint, expr.hir_id, span, message, |diag| match replacement {
        Some(after) => suggest(cx, expr.hir_id, diag, span, help, format!("{after}{suffix}"), site.applicability),
        None => {
            diag.help(help);
        }
    });
}

fn render(site: &mut Site<'_, '_>, form: &rustc_ast::Expr, operand: bool) -> Option<Sugg<'static>> {
    match &form.kind {
        rustc_ast::ExprKind::Path(None, named) => site.hole(named.as_single_argless_ident()?.as_str()),
        rustc_ast::ExprKind::AddrOf(_, mutability, part)
            if let rustc_ast::ExprKind::Path(None, path) = &part.kind
                && let Some(ident) = path.as_single_argless_ident()
                && let Some(hole) = site.form.rewrite.holes.iter().position(|&(hole, _)| ident.as_str() == hole) =>
        {
            let (typeck, held) = (site.cx.typeck_results(), site.holes[hole]);
            let target = typeck.expr_ty_adjusted(held);
            let borrow = |written: Sugg<'static>| if mutability.is_mut() { written.mut_addr() } else { written.addr() };
            let adjusted = |written: Sugg<'static>, adjustment: &Adjustment<'_>| match adjustment.kind {
                Adjust::Deref(_) => written.deref(),
                Adjust::Borrow(_) => borrow(written),
                _ => written,
            };
            Some(match (operand, typeck.expr_ty(held) == target) {
                (false, _) => {
                    let place = held.peel_borrows();
                    let written = site.written(place);
                    if typeck.expr_ty(place).is_ref() { written } else { borrow(written) }
                }
                (true, true) => site.written(held),
                (true, false) => typeck.expr_adjustments(held).iter().take_while_inclusive(|step| step.target != target).fold(site.written(held), adjusted),
            })
        }
        rustc_ast::ExprKind::Binary(operator, left, right) => Some(make_binop(operator.node, &render(site, left, true)?, &render(site, right, true)?)),
        rustc_ast::ExprKind::MethodCall(call) => {
            let (receiver, arguments) = (render(site, &call.receiver, true)?.maybe_paren(), call.args.iter().map(|argument| render(site, argument, false)).collect::<Option<Vec<_>>>()?);
            Some(Sugg::NonParen(format!("{receiver}.{}({})", call.seg.ident, arguments.iter().format(", ")).into()))
        }
        rustc_ast::ExprKind::Try(part) => Some(Sugg::NonParen(format!("{}?", render(site, part, true)?.maybe_paren()).into())),
        rustc_ast::ExprKind::Call(callee, arguments) => {
            let arguments = arguments.iter().map(|argument| render(site, argument, false)).collect::<Option<Vec<_>>>()?;
            let (tcx, item, text) = (site.cx.tcx, site.form.called?, pprust::expr_to_string(callee));
            let parent = |member| impl_owner(tcx, member).opt_def_id().unwrap_or_else(|| tcx.parent(member));
            let qualifier = for_each_expr_without_closures(site.expr, |part| match part.kind {
                ExprKind::Call(Expr { kind: ExprKind::Path(path), span, .. }, _)
                    if span.ctxt() == site.ctxt
                        && let last = last_path_segment(path)
                        && last.ident.span.lo() > span.lo()
                        && fn_def_id(site.cx, part).map(parent) == Some(parent(item)) =>
                    ControlFlow::Break(span.with_hi(last.ident.span.lo())),
                _ => ControlFlow::Continue(()),
            });
            let function = match qualifier {
                Some(qualifier) => Some(format!("{}{}", snippet(site.cx, qualifier, ".."), tcx.item_name(item))),
                None if text.starts_with("::") => (std_or_core(site.cx) == Some("std")).then_some(text),
                None => text.starts_with('<').then_some(text),
            }?;
            Some(Sugg::NonParen(format!("{function}({})", arguments.iter().format(", ")).into()))
        }
        _ => None,
    }
}
