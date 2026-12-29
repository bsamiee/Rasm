use core::iter;
use core::ops::ControlFlow;

use clippy_utils::res::{MaybeDef as _, MaybeQPath as _, MaybeResPath as _};
use clippy_utils::visitors::{for_each_expr_without_closures, is_local_used};
use clippy_utils::{get_parent_expr, is_from_proc_macro, peel_hir_expr_while, sym};
use itertools::Itertools as _;
use rustc_attr_ir::LangItem;
use rustc_hir::def::DefKind;
use rustc_hir::def_id::DefId;
use rustc_hir::{Arm, BindingMode, Block, BorrowKind, CaptureBy, ClosureKind, Expr, ExprKind, HirId, LoopSource, MatchSource, Mutability, Node, Pat, PatKind, Stmt, StmtKind, YieldSource};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_span::Symbol;
use rustc_span::hygiene::DesugaringKind;

use crate::bodies::parameter_of;
use crate::origins::expanded_externally;
use crate::report::emit;
use crate::types::{called_once, fn_once_outputs};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Statement {
    Loop(LoopSource),
    Conditional,
    Inert,
    Mapped,
    Exit,
    Refusal,
    Assignment(Symbol),
}

impl Statement {
    fn report<'tcx>(self, cx: &LateContext<'tcx>, expr: &Expr<'tcx>) {
        let authored = match expr.span.desugaring_kind() {
            None => Some(expr.span),
            Some(DesugaringKind::ForLoop) if matches!(self, Self::Loop(LoopSource::ForLoop)) => expr.span.parent_callsite(),
            Some(DesugaringKind::QuestionMark) if matches!(self, Self::Refusal) => expr.span.parent_callsite(),
            Some(_) => None,
        };
        let written = match (self, expr.kind) {
            (Self::Mapped, ExprKind::MethodCall(_, receiver, ..)) => receiver,
            (Self::Loop(_) | Self::Conditional | Self::Inert | Self::Mapped | Self::Exit | Self::Refusal | Self::Assignment(_), _) => expr,
        };

        authored.filter(|&span| !expanded_externally(cx, span) && (expr.span.from_expansion() || !is_from_proc_macro(cx, written))).into_iter().for_each(|span| {
            let (message, help) = match self {
                Self::Loop(source) => {
                    let help = match source {
                        LoopSource::ForLoop => "choose the iterator or stream operation that yields the result or performs the effect",
                        LoopSource::Loop | LoopSource::While => "express the advancing state and stopping condition together, and retain work discovered during traversal",
                    };
                    (format!("`{}` loop runs statements", source.name()), help.to_owned())
                }
                Self::Conditional => ("`if` without `else` runs a statement".to_owned(), "restate the branch with `bool::then` or `Option::filter`".to_owned()),
                Self::Inert => (
                    "`match` with an empty arm runs its other arm as a statement".to_owned(),
                    "yield what the other arm reads as an `Option` and run its effect with `.into_iter().for_each(..)`, or gate an effect reading no binding with `matches!(..).then(..)`".to_owned(),
                ),
                Self::Mapped => ("`map` runs a unit closure for its effect".to_owned(), "run the effect with `.into_iter().for_each(..)`".to_owned()),
                Self::Exit => ("`return` exits before the tail".to_owned(), "restate the exit with `?` or a tail `match`".to_owned()),
                Self::Refusal => ("`Err(..)?` exits before the tail".to_owned(), "yield `Err` from the arm and apply `?` to the enclosing `match`, or end the body in `Err`".to_owned()),
                Self::Assignment(name) => (format!("`{name}` is reassigned"), format!("bind each value of `{name}` once with `let`")),
            };
            emit(cx, STATEMENT_CONTROL_FLOW, expr.hir_id, span, message, |diag| {
                diag.help(help);
            });
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn prunes<'tcx>(cx: &LateContext<'tcx>, closure: &'tcx Expr<'tcx>, body: &'tcx Expr<'tcx>, updated: HirId, local: HirId) -> bool {
    let outcome = |expr| {
        peel_hir_expr_while(expr, |expr| match expr.kind {
            ExprKind::Block(&Block { expr: Some(value), .. }, _) | ExprKind::DropTemps(value) => Some(value),
            _ => None,
        })
    };
    let tcx = cx.tcx;
    let visitor = get_parent_expr(cx, closure)
        .filter(|borrow| matches!(borrow.kind, ExprKind::AddrOf(BorrowKind::Ref, Mutability::Mut, argument) if argument.hir_id == closure.hir_id))
        .and_then(|borrow| get_parent_expr(cx, borrow).and_then(|call| parameter_of(cx, call, borrow)))
        .is_some();
    let verdict = |branch: &'tcx Expr<'tcx>| {
        let result = outcome(branch);
        match result.kind {
            ExprKind::Call(constructor, _) => constructor,
            _ => result,
        }
        .res(cx)
        .ctor_parent(cx)
        .filter(|&variant| tcx.def_kind(variant) == DefKind::Variant)
    };
    let stops = |branch: &'tcx Expr<'tcx>, advanced: DefId| verdict(branch).is_some_and(|variant| variant != advanced && tcx.parent(variant) == tcx.parent(advanced));
    let body = outcome(body);
    let ancestry = || iter::once(updated).chain(tcx.hir_parent_id_iter(updated));
    let reads_local = |expr| is_local_used(cx, expr, local);
    visitor
        && match body.kind {
            ExprKind::Match(subject, branches, MatchSource::Normal | MatchSource::Postfix) => ancestry()
                .tuple_windows()
                .find_map(|(child, arm, parent)| match tcx.hir_node(arm) {
                    Node::Arm(arm) if parent == body.hir_id && arm.body.hir_id == child => verdict(arm.body),
                    _ => None,
                })
                .is_some_and(|advanced| {
                    let reads = reads_local(subject);
                    branches.iter().any(|branch| stops(branch.body, advanced) && (reads || branch.guard.is_some_and(reads_local)))
                }),
            ExprKind::If(test, yes, Some(no)) => {
                let taken = ancestry().tuple_windows().find_map(|(child, parent)| (parent == body.hir_id).then_some(child));
                reads_local(test)
                    && [(yes, no), (no, yes)]
                        .into_iter()
                        .find(|(branch, _)| Some(branch.hir_id) == taken)
                        .and_then(|(branch, other)| verdict(branch).map(|advanced| (advanced, other)))
                        .is_some_and(|(advanced, other)| stops(other, advanced))
            }
            _ => false,
        }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(STATEMENT_CONTROL_FLOW: "loops, `if` without `else`, empty match arms, `map` for effects, early `return`, `Err(..)?` and local reassignment");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let tcx = cx.tcx;
        let found = match expr.kind {
            ExprKind::Loop(body, _, LoopSource::ForLoop, _)
                if tcx.coroutine_is_gen(tcx.hir_enclosing_body_owner(expr.hir_id).to_def_id())
                    && for_each_expr_without_closures(body, |part| match part.kind {
                        ExprKind::Yield(_, YieldSource::Yield) => ControlFlow::Break(()),
                        _ => ControlFlow::Continue(()),
                    })
                    .is_some() =>
                None,
            ExprKind::Loop(_, _, source, _) => Some(Statement::Loop(source)),
            ExprKind::Ret(_) => iter::once(expr.hir_id)
                .chain(tcx.hir_parent_id_iter(expr.hir_id))
                .tuple_windows()
                .find_map(|(child, parent)| match tcx.hir_node(parent) {
                    Node::Arm(&Arm { guard: Some(guard), .. }) => (guard.hir_id == child).then_some(false),
                    Node::Stmt(Stmt { kind: StmtKind::Semi(_) | StmtKind::Expr(_), .. }) | Node::Expr(Expr { kind: ExprKind::Block(..) | ExprKind::DropTemps(_), .. }) | Node::Arm(_) => None,
                    Node::Block(&Block { expr: Some(value), .. }) => (value.hir_id != child).then_some(false),
                    Node::Block(&Block { stmts: [.., last], .. }) => (last.hir_id != child).then_some(false),
                    Node::Expr(Expr { kind: ExprKind::If(condition, ..), .. }) => (condition.hir_id == child).then_some(false),
                    Node::Expr(Expr { kind: ExprKind::Match(scrutinee, ..), .. }) => (scrutinee.hir_id == child).then_some(false),
                    Node::Expr(Expr { kind: ExprKind::Closure(_), .. }) | Node::Item(_) | Node::ImplItem(_) | Node::TraitItem(_) => Some(true),
                    _ => Some(false),
                })
                .filter(|finished| !finished)
                .map(|_| Statement::Exit),
            ExprKind::Assign(target, value, _)
                if let Some(local) = target.res_local_id()
                    && let owner = tcx.hir_enclosing_body_owner(expr.hir_id)
                    && let Node::Expr(closure @ Expr { kind: ExprKind::Closure(held), .. }) = tcx.hir_node(tcx.local_def_id_to_hir_id(owner))
                    && tcx.hir_enclosing_body_owner(local) != owner
                    && held.kind == ClosureKind::Closure
                    && held.capture_clause == CaptureBy::Ref
                    && let body = tcx.hir_body(held.body).value
                    && (prunes(cx, closure, body, expr.hir_id, local)
                        || (body.hir_id == expr.hir_id
                            || matches!(body.kind, ExprKind::Block(block, _)
                                if tcx.hir_parent_iter(expr.hir_id).find(|(_, parent)| !matches!(parent, Node::Stmt(_))).is_some_and(|(parent, _)| parent == block.hir_id)))
                            && get_parent_expr(cx, closure).and_then(|call| parameter_of(cx, call, closure)).is_some_and(|(callee, parameter)| {
                                called_once(tcx, callee, parameter) && fn_once_outputs(tcx, callee).any(|(callable, output)| callable == parameter && (output.is_unit() || output.is_bool()))
                            })
                            && !is_local_used(cx, value, local)
                            && match body.kind {
                                ExprKind::Block(block, _) => block
                                    .stmts
                                    .iter()
                                    .all(|stmt| matches!(stmt.kind, StmtKind::Semi(written) | StmtKind::Expr(written) if written.hir_id == expr.hir_id) || !is_local_used(cx, stmt, local)),
                                _ => true,
                            }) =>
                None,
            ExprKind::Assign(target, ..)
                if let Some(local) = target.res_local_id()
                    && matches!(tcx.hir_node(local), Node::Pat(Pat { kind: PatKind::Binding(BindingMode(_, Mutability::Mut), ..), .. })) =>
                Some(Statement::Assignment(tcx.hir_name(local))),
            ExprKind::Match(scrutinee, arms, MatchSource::TryDesugar(_))
                if let ExprKind::Call(branch, [tried]) = scrutinee.kind
                    && let ExprKind::Path(branch) = branch.kind
                    && tcx.qpath_is_lang_item(branch, LangItem::TryTraitBranch)
                    && let ExprKind::Call(constructor, [_]) = tried.kind
                    && constructor.res(cx).ctor_parent(cx).is_lang_item(cx, LangItem::ResultErr)
                    && arms.iter().any(|arm| matches!(arm.body.kind, ExprKind::Ret(_))) =>
                Some(Statement::Refusal),
            ExprKind::Match(_, [first, second], MatchSource::Normal | MatchSource::Postfix)
                if let [lone, other] = [first, second].map(|arm| matches!(arm.body.kind, ExprKind::Tup([]) | ExprKind::Block(&Block { stmts: [], expr: None, .. }, _)))
                    && lone != other =>
                Some(Statement::Inert),
            ExprKind::AssignOp(_, target, _) => target.res_local_id().map(|local| Statement::Assignment(tcx.hir_name(local))),
            _ => None,
        };
        found.into_iter().for_each(|statement| statement.report(cx, expr));
    }

    fn check_stmt(&mut self, cx: &LateContext<'tcx>, stmt: &'tcx Stmt<'tcx>) {
        let typeck = cx.typeck_results();
        let found = match stmt.kind {
            StmtKind::Semi(expr) | StmtKind::Expr(expr) if let ExprKind::If(_, _, None) = expr.kind => Some((Statement::Conditional, expr)),
            StmtKind::Semi(expr)
                if let ExprKind::MethodCall(segment, receiver, [_], _) = expr.kind
                    && segment.ident.name == sym::map
                    && matches!(typeck.expr_ty(receiver).opt_diag_name(cx), Some(sym::Option | sym::Result))
                    && let ty::Adt(_, arguments) = typeck.expr_ty(expr).kind()
                    && arguments.type_at(0).is_unit() =>
                Some((Statement::Mapped, expr)),
            _ => None,
        };
        found.into_iter().for_each(|(statement, expr)| statement.report(cx, expr));
    }
}
