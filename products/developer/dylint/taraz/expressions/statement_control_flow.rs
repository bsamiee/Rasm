use core::iter;

use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::{is_local_used, local_used_once};
use clippy_utils::{fn_def_id, get_parent_expr, is_from_proc_macro};
use itertools::Itertools as _;
use rustc_attr_ir::LangItem;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::DefId;
use rustc_hir::{BindingMode, Block, BorrowKind, CaptureBy, ClosureKind, Expr, ExprKind, HirId, LoopSource, MatchSource, Mutability, Node, Pat, PatKind, Stmt, StmtKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, Binder, CallerBoundsIterator as _, Clause, TyCtxt};
use rustc_span::Symbol;
use rustc_span::hygiene::DesugaringKind;

use crate::{Shared, bounds_of, emit, expanded_externally, parameter_of, paths, resolve};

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
        let authored = match expr.span.desugaring_kind() {
            None => Some(expr.span),
            Some(DesugaringKind::ForLoop) if matches!(self, Self::Loop(LoopSource::ForLoop)) => expr.span.parent_callsite(),
            Some(_) => None,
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

pub(crate) struct Pass {
    neighbors: FxHashSet<DefId>,
    controls: FxHashMap<DefId, bool>,
}

lint!(Pass; STATEMENT_CONTROL_FLOW: "loops, `if` statements without `else`, `return` before the tail, and reassignment of local variables");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self {
            neighbors: paths(tcx, PathNS::Value, &["static_aabb2d_index::StaticAABB2DIndex::visit_neighbors", "static_aabb2d_index::StaticAABB2DIndex::visit_neighbors_with_queue"]),
            controls: resolve(tcx, PathNS::Value, &[("static_aabb2d_index::Control::Break", true), ("static_aabb2d_index::Control::Continue", false)]),
        }
    }

    fn prunes<'tcx>(&self, cx: &LateContext<'tcx>, closure: &'tcx Expr<'tcx>, body: &'tcx Expr<'tcx>, updated: HirId, local: HirId) -> bool {
        fn outcome<'tcx>(expr: &'tcx Expr<'tcx>) -> &'tcx Expr<'tcx> {
            match expr.kind {
                ExprKind::Block(&Block { expr: Some(value), .. }, _) | ExprKind::DropTemps(value) => outcome(value),
                _ => expr,
            }
        }
        let visitor = !self.neighbors.is_empty()
            && get_parent_expr(cx, closure)
                .filter(|borrow| matches!(borrow.kind, ExprKind::AddrOf(BorrowKind::Ref, Mutability::Mut, argument) if argument.hir_id == closure.hir_id))
                .and_then(|borrow| get_parent_expr(cx, borrow).and_then(|call| parameter_of(cx, call, borrow)))
                .is_some_and(|(callee, _)| self.neighbors.contains(&callee));
        let control = |branch: &'tcx Expr<'tcx>| {
            let result = outcome(branch);
            match result.kind {
                ExprKind::Path(path) => cx.qpath_res(&path, result.hir_id).opt_def_id(),
                _ => fn_def_id(cx, result),
            }
            .and_then(|declared| self.controls.get(&declared).copied())
        };
        let advances = |branch: &'tcx Expr<'tcx>| control(branch) == Some(false) && cx.tcx.hir_parent_id_iter(updated).any(|held| held == branch.hir_id);
        visitor
            && match outcome(body).kind {
                ExprKind::Match(subject, branches, MatchSource::Normal | MatchSource::Postfix) =>
                    branches.iter().any(|branch| advances(branch.body))
                        && branches.iter().any(|branch| control(branch.body) == Some(true) && (is_local_used(cx, subject, local) || branch.guard.is_some_and(|guard| is_local_used(cx, guard, local)))),
                ExprKind::If(test, yes, Some(no)) => is_local_used(cx, test, local) && (control(yes) == Some(true) && advances(no) || control(no) == Some(true) && advances(yes)),
                _ => false,
            }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let found = match expr.kind {
            ExprKind::Loop(_, _, source, _) => Some(Statement::Loop(source)),
            ExprKind::Ret(_) => {
                let tcx = cx.tcx;
                iter::once(expr.hir_id)
                    .chain(tcx.hir_parent_id_iter(expr.hir_id))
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
                    .filter(|finished| !finished)
                    .map(|_| Statement::Exit)
            }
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
                                if tcx.hir_parent_iter(expr.hir_id).find(|(_, parent)| !matches!(parent, Node::Stmt(_))).is_some_and(|(parent, _)| parent == block.hir_id));
                        self.prunes(cx, closure, body, expr.hir_id, local)
                            || (direct
                                && get_parent_expr(cx, closure).and_then(|call| parameter_of(cx, call, closure)).is_some_and(|(callee, parameter)| {
                                    bounds_of(tcx, callee, parameter).filter_map(|bound| tcx.fn_trait_kind_from_def_id(bound.def_id())).eq([ty::ClosureKind::FnOnce])
                                        && tcx.param_env(callee).caller_bounds().non_trait_clauses().iter().filter_map(Clause::as_projection_clause).map(Binder::skip_binder).any(|bound| {
                                            bound.self_ty() == parameter
                                                && tcx.is_lang_item(bound.trait_def_id(tcx), LangItem::FnOnce)
                                                && bound.term.as_type().is_some_and(|output| output.is_unit() || output.is_bool())
                                        })
                                })
                                && local_used_once(cx, body, local).is_some_and(|use_| use_.hir_id == target.hir_id))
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
