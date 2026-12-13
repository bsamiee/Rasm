use core::iter;

use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::res::MaybeResPath as _;
use itertools::Itertools as _;
use rustc_hir::{Expr, ExprKind, HirId, LoopSource, Node, Stmt, StmtKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TyCtxt;
use rustc_span::{Span, Symbol};

use crate::expanded_externally;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Statement {
    Loop(LoopSource),
    Conditional,
    Exit,
    Assignment(Symbol),
}

impl Statement {
    fn report(self, cx: &LateContext<'_>, node: HirId, span: Span) {
        let (message, help) = match self {
            Self::Loop(source) =>
                (format!("`{}` loop runs statements", source.name()), "restate the loop as an iterator or stream chain over `map`, `filter`, `fold`, `try_fold`, or `for_each`".to_owned()),
            Self::Conditional => ("`if` without `else` runs a statement".to_owned(), "restate the branch with `bool::then` or `Option::filter`".to_owned()),
            Self::Exit => ("`return` exits before the tail".to_owned(), "restate the exit with `?` or a tail `match`".to_owned()),
            Self::Assignment(name) => (format!("`{name}` is reassigned"), format!("bind each value of `{name}` once with `let`")),
        };
        span_lint_hir_and_then(cx, STATEMENT_CONTROL_FLOW, node, span, message, |diag| {
            diag.help(help);
        });
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

lint!(STATEMENT_CONTROL_FLOW: "loops, `if` statements without `else`, `return` before the tail, and assignment to locals");

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tail(tcx: TyCtxt<'_>, exit: HirId) -> bool {
    iter::once(exit)
        .chain(tcx.hir_parent_id_iter(exit))
        .tuple_windows()
        .find_map(|(child, parent)| match tcx.hir_node(parent) {
            Node::Stmt(Stmt { kind: StmtKind::Semi(_) | StmtKind::Expr(_), .. }) | Node::Expr(Expr { kind: ExprKind::Block(..) | ExprKind::DropTemps(_), .. }) => None,
            Node::Block(block) => (block.expr.map_or_else(|| block.stmts.last().map(|stmt| stmt.hir_id), |value| Some(value.hir_id)) != Some(child)).then_some(false),
            Node::Expr(Expr { kind: ExprKind::If(condition, ..), .. }) => (condition.hir_id == child).then_some(false),
            Node::Expr(Expr { kind: ExprKind::Match(scrutinee, ..), .. }) => (scrutinee.hir_id == child).then_some(false),
            Node::Arm(arm) => arm.guard.is_some_and(|guard| guard.hir_id == child).then_some(false),
            Node::Expr(Expr { kind: ExprKind::Closure(_), .. }) | Node::Item(_) | Node::ImplItem(_) | Node::TraitItem(_) => Some(true),
            _ => Some(false),
        })
        .unwrap_or(true)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let found = match expr.kind {
            ExprKind::Loop(_, _, source, _) => Some((Statement::Loop(source), expr.span.desugaring_kind().and_then(|_| expr.span.parent_callsite()).unwrap_or(expr.span))),
            ExprKind::Ret(_) if !tail(cx.tcx, expr.hir_id) => Some((Statement::Exit, expr.span)),
            ExprKind::Assign(target, ..) | ExprKind::AssignOp(_, target, _) => target.res_local_id().map(|local| (Statement::Assignment(cx.tcx.hir_name(local)), expr.span)),
            _ => None,
        };
        found.filter(|&(_, span)| !expanded_externally(cx, span)).into_iter().for_each(|(statement, span)| statement.report(cx, expr.hir_id, span));
    }

    fn check_stmt(&mut self, cx: &LateContext<'tcx>, stmt: &'tcx Stmt<'tcx>) {
        if let StmtKind::Semi(expr) | StmtKind::Expr(expr) = stmt.kind
            && let ExprKind::If(_, _, None) = expr.kind
            && !expanded_externally(cx, expr.span)
        {
            Statement::Conditional.report(cx, expr.hir_id, expr.span);
        }
    }
}
