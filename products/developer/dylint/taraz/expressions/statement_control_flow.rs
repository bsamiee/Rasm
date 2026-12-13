use core::iter;

use clippy_utils::res::MaybeResPath as _;
use clippy_utils::visitors::local_used_once;
use clippy_utils::{get_parent_expr, is_from_proc_macro};
use itertools::Itertools as _;
use rustc_attr_ir::LangItem;
use rustc_hir::{BindingMode, CaptureBy, ClosureKind, Expr, ExprKind, HirId, LoopSource, Mutability, Node, Pat, PatKind, Stmt, StmtKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, Binder, CallerBoundsIterator as _, Clause, TyCtxt};
use rustc_span::Symbol;
use rustc_span::hygiene::DesugaringKind;

use crate::{bounds_of, emit, expanded_externally, parameter_of};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Statement {
    Loop(LoopSource),
    Conditional,
    Exit,
    Assignment(Symbol),
}

impl Statement {
    fn report<'tcx>(self, cx: &LateContext<'tcx>, expr: &Expr<'tcx>) {
        let authored = match (self, expr.span.desugaring_kind()) {
            (_, None) => Some(expr.span),
            (Self::Loop(LoopSource::ForLoop), Some(DesugaringKind::ForLoop)) => expr.span.parent_callsite(),
            (_, Some(_)) => None,
        };
        authored.filter(|&span| !expanded_externally(cx, span) && (expr.span.from_expansion() || !is_from_proc_macro(cx, expr))).into_iter().for_each(|span| {
            let (message, help) = match self {
                Self::Loop(source) =>
                    (format!("`{}` loop runs statements", source.name()), "restate the loop as an iterator or stream chain over `map`, `filter`, `fold`, `try_fold`, or `for_each`".to_owned()),
                Self::Conditional => ("`if` without `else` runs a statement".to_owned(), "restate the branch with `bool::then` or `Option::filter`".to_owned()),
                Self::Exit => ("`return` exits before the tail".to_owned(), "restate the exit with `?` or a tail `match`".to_owned()),
                Self::Assignment(name) => (format!("`{name}` is reassigned"), format!("bind each value of `{name}` once with `let`")),
            };
            emit(cx, STATEMENT_CONTROL_FLOW, expr.hir_id, span, message, |diag| {
                diag.help(help);
            });
        });
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

lint!(STATEMENT_CONTROL_FLOW: "loops, `if` statements without `else`, `return` before the tail, and reassignment of local variables");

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
            ExprKind::Loop(_, _, source, _) => Some(Statement::Loop(source)),
            ExprKind::Ret(_) if !tail(cx.tcx, expr.hir_id) => Some(Statement::Exit),
            ExprKind::Assign(target, ..)
                if let Some(local) = target.res_local_id()
                    && matches!(cx.tcx.hir_node(local), Node::Pat(Pat { kind: PatKind::Binding(BindingMode(_, Mutability::Mut), ..), .. })) =>
            {
                let tcx = cx.tcx;
                let owner = tcx.hir_enclosing_body_owner(expr.hir_id);
                let transferred = match tcx.hir_node(tcx.local_def_id_to_hir_id(owner)) {
                    Node::Expr(closure @ Expr { kind: ExprKind::Closure(held), .. })
                        if tcx.hir_enclosing_body_owner(local) != owner && held.kind == ClosureKind::Closure && held.capture_clause == CaptureBy::Ref =>
                    {
                        let body = tcx.hir_body(held.body).value;
                        let direct = body.hir_id == expr.hir_id
                            || matches!(body.kind, ExprKind::Block(block, _)
                            if block.expr.is_some_and(|tail| tail.hir_id == expr.hir_id) || block.stmts.iter().any(|step| {
                                matches!(step.kind, StmtKind::Expr(value) | StmtKind::Semi(value) if value.hir_id == expr.hir_id)
                            }));
                        direct
                            && get_parent_expr(cx, closure).and_then(|call| parameter_of(cx, call, closure)).is_some_and(|(callee, parameter)| {
                                bounds_of(tcx, callee, parameter).filter_map(|bound| tcx.fn_trait_kind_from_def_id(bound.def_id())).eq([ty::ClosureKind::FnOnce])
                                    && tcx.param_env(callee).caller_bounds().non_trait_clauses().iter().filter_map(Clause::as_projection_clause).map(Binder::skip_binder).any(|bound| {
                                        bound.self_ty() == parameter
                                            && tcx.is_lang_item(bound.trait_def_id(tcx), LangItem::FnOnce)
                                            && bound.term.as_type().is_some_and(|output| output.is_unit() || output.is_bool())
                                    })
                            })
                            && local_used_once(cx, body, local).is_some_and(|use_| use_.hir_id == target.hir_id)
                    }
                    _ => false,
                };
                (!transferred).then(|| Statement::Assignment(tcx.hir_name(local)))
            }
            ExprKind::AssignOp(_, target, _) => target.res_local_id().map(|local| Statement::Assignment(cx.tcx.hir_name(local))),
            _ => None,
        };
        found.into_iter().for_each(|statement| statement.report(cx, expr));
    }

    fn check_stmt(&mut self, cx: &LateContext<'tcx>, stmt: &'tcx Stmt<'tcx>) {
        if let StmtKind::Semi(expr) | StmtKind::Expr(expr) = stmt.kind
            && let ExprKind::If(_, _, None) = expr.kind
        {
            Statement::Conditional.report(cx, expr);
        }
    }
}
