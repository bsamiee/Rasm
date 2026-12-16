use core::iter;

use clippy_utils::get_async_fn_body;
use itertools::Itertools as _;
use rustc_hir::intravisit::FnKind;
use rustc_hir::{Arm, Body, Expr, ExprKind, FnDecl, MatchSource, Node};
use rustc_lint::{LateContext, LateLintPass};
use rustc_span::Span;
use rustc_span::def_id::LocalDefId;

use crate::{emit, expanded_externally, item_path};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(NESTED_LOGIC: "function bodies nesting closures, blocks, branch and arm bodies, and loops past 3 levels");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, body: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let tcx = cx.tcx;
        let root = get_async_fn_body(tcx, body).unwrap_or(body.value).hir_id;
        (!matches!(kind, FnKind::Closure) && !expanded_externally(cx, span))
            .then(|| tcx.opt_hir_owner_nodes(function))
            .flatten()
            .into_iter()
            .flat_map(|owned| owned.nodes.iter())
            .filter_map(|parented| match parented.node {
                Node::Expr(expr) => Some(expr),
                _ => None,
            })
            .map(|expr| (expr.span, iter::once((expr.hir_id, Node::Expr(expr))).chain(tcx.hir_parent_iter(expr.hir_id)).take_while_inclusive(|&(node, _)| node != root).collect::<Vec<_>>()))
            .filter(|(_, path)| path.last().is_some_and(|&(node, _)| node == root))
            .map(|(deepest, path)| {
                (
                    path.iter()
                        .tuple_windows()
                        .filter(|&(&(_, node), &(_, parent))| match (node, parent) {
                            (Node::Expr(expr), _) if expr.span.from_expansion() => false,
                            (Node::Expr(Expr { kind: ExprKind::Block(..) | ExprKind::Loop(..), .. }), _) => true,
                            (Node::Expr(Expr { kind: ExprKind::Closure(closure), .. }), _) => !matches!(tcx.hir_body(closure.body).value.kind, ExprKind::Block(..)),
                            (Node::Expr(_), Node::Arm(&Arm { hir_id, .. })) =>
                                matches!(tcx.parent_hir_node(hir_id), Node::Expr(Expr { kind: ExprKind::Match(_, _, MatchSource::Normal | MatchSource::Postfix), .. })),
                            _ => false,
                        })
                        .count(),
                    deepest,
                )
            })
            .max_by_key(|&(levels, _)| levels)
            .filter(|&(levels, _)| levels > 3)
            .into_iter()
            .for_each(|(levels, deepest)| {
                let name = item_path(cx, function.to_def_id());
                emit(cx, NESTED_LOGIC, tcx.local_def_id_to_hir_id(function), tcx.def_span(function), format!("`{name}` nests logic {levels} levels, restate it as one flat chain"), |diag| {
                    diag.span_note(deepest, "deepest level here");
                });
            });
    }
}
