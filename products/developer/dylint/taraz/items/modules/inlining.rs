use core::ops::ControlFlow;

use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{fn_def_id, get_async_fn_body, get_parent_expr, peel_blocks_with_stmt, sym};
use rustc_hir::def::DefKind;
use rustc_hir::def_id::LocalDefId;
use rustc_hir::{BlockCheckMode, Expr, ExprKind, HirId, MatchSource, Node, UnsafeSource};
use rustc_lint::LateContext;

use crate::bodies::{NESTING_LIMIT, deepest, fn_item_value, levels};
use crate::origins::workspace_def;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn movable(cx: &LateContext<'_>, target: LocalDefId, caller: LocalDefId, read: HirId) -> bool {
    let tcx = cx.tcx;
    tcx.hir_maybe_body_owned_by(target).is_some_and(|body| {
        let value = peel_blocks_with_stmt(get_async_fn_body(tcx, body).unwrap_or(body.value));
        let typeck = tcx.typeck_body(body.id());
        let context = LateContext { enclosing_body: Some(body.id()), typeck_results: Some(typeck), param_env: tcx.param_env(target), ..*cx };
        let mut foreign = None;
        let scoped = for_each_expr_without_closures(value, |part| match part.kind {
            _ if part.span.from_expansion() => ControlFlow::Continue(()),
            ExprKind::Block(block, _) if matches!(block.rules, BlockCheckMode::UnsafeBlock(UnsafeSource::UserProvided)) || !block.stmts.is_empty() => ControlFlow::Break(()),
            ExprKind::Loop(..) | ExprKind::Ret(_) => ControlFlow::Break(()),
            ExprKind::Match(input, _, MatchSource::Normal | MatchSource::Postfix)
                if typeck.expr_ty_adjusted(input).peel_refs().ty_adt_def().is_some_and(|adt| adt.is_enum() && workspace_def(cx, adt.did())) =>
                ControlFlow::Break(()),
            ExprKind::Call(..) if fn_def_id(&context, part).is_diag_item(&context, sym::mem_drop) => ControlFlow::Break(()),
            ExprKind::Call(function, _)
                if let Some(native) = function.basic_res().opt_def_id()
                    && tcx.def_kind(tcx.parent(native)) == DefKind::ForeignMod
                    && foreign.replace(native).is_some_and(|earlier| earlier != native) =>
                ControlFlow::Break(()),
            _ => ControlFlow::Continue(()),
        })
        .is_some();
        !scoped && fits_at(cx, target, caller, read).unwrap_or(true)
    })
}

fn fits_at(cx: &LateContext<'_>, target: LocalDefId, caller: LocalDefId, read: HirId) -> Option<bool> {
    let tcx = cx.tcx;
    let reading = match tcx.hir_node(read) {
        Node::Expr(expr) => Some(expr),
        _ => None,
    }?;
    let call = match reading.kind {
        ExprKind::MethodCall(..) => Some(reading),
        _ => get_parent_expr(cx, reading).filter(|call| matches!(call.kind, ExprKind::Call(function, _) if function.hir_id == read)),
    };
    let body = tcx.hir_maybe_body_owned_by(caller)?;
    let root = get_async_fn_body(tcx, body).unwrap_or(body.value).hir_id;
    let depth = levels(tcx, root, read)?;
    let awaiting = call
        .and_then(|call| tcx.hir_parent_id_iter(call.hir_id).filter(|&parent| matches!(tcx.hir_node(parent), Node::Expr(_))).nth(1))
        .is_some_and(|scrutinee| matches!(tcx.hir_node(scrutinee), Node::Expr(Expr { kind: ExprKind::Match(_, _, MatchSource::AwaitDesugar), .. })));
    let wrapped = match call {
        Some(_) => tcx.asyncness(target).is_async() && !awaiting,
        None => fn_item_value(cx, reading).is_some(),
    };
    Some(depth + usize::from(wrapped) + deepest(tcx, target).map_or(0, |(levels, _)| levels) <= NESTING_LIMIT)
}
