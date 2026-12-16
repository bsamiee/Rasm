use core::ops::ControlFlow;
use core::{iter, slice};

use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::{Descend, for_each_expr};
use clippy_utils::{expr_or_init, find_binding_init, fn_def_id};
use itertools::Itertools as _;
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{Body, ClosureKind, Expr, ExprKind, HirId, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_span::sym;

use crate::{emit, expanded_externally, paths};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| {
    let updates = paths(tcx, PathNS::Value, &["arc_swap::ArcSwapAny::rcu"]);
    let methods = |listed: &[&str]| if updates.is_empty() { FxHashSet::default() } else { paths(tcx, PathNS::Value, listed) };
    let effects = methods(&[
        "std::sync::mpsc::Sender::send",
        "std::sync::mpsc::SyncSender::send",
        "std::sync::mpsc::SyncSender::try_send",
        "tokio::sync::broadcast::Sender::send",
        "tokio::sync::mpsc::UnboundedSender::send",
        "tokio::sync::mpsc::Sender::try_send",
        "tokio::sync::mpsc::Sender::blocking_send",
        "tokio::sync::watch::Sender::send",
        "tokio::sync::watch::Sender::send_replace",
        "tokio::sync::watch::Sender::send_modify",
        "tokio::sync::watch::Sender::send_if_modified",
        "tokio::sync::Notify::notify_one",
        "tokio::sync::Notify::notify_last",
        "tokio::sync::Notify::notify_waiters",
    ]);
    let eager = methods(&[
        "core::option::Option::map",
        "core::option::Option::map_or",
        "core::option::Option::map_or_else",
        "core::option::Option::and_then",
        "core::option::Option::or_else",
        "core::option::Option::filter",
        "core::option::Option::get_or_insert_with",
        "core::option::Option::inspect",
        "core::option::Option::is_none_or",
        "core::option::Option::is_some_and",
        "core::option::Option::ok_or_else",
        "core::option::Option::take_if",
        "core::option::Option::unwrap_or_else",
        "core::result::Result::map",
        "core::result::Result::map_or",
        "core::result::Result::map_or_else",
        "core::result::Result::map_err",
        "core::result::Result::and_then",
        "core::result::Result::or_else",
        "core::result::Result::inspect",
        "core::result::Result::inspect_err",
        "core::result::Result::is_err_and",
        "core::result::Result::is_ok_and",
        "core::result::Result::unwrap_or_else",
    ]);
} Pass {
    updates: FxHashSet<DefId> = updates,
    effects: FxHashSet<DefId> = effects,
    eager: FxHashSet<DefId> = eager,
}; EFFECT_IN_RCU: "sends and notifications to shared observers from an `ArcSwapAny::rcu` callback");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, call: &'tcx Expr<'tcx>) {
        let entered = match call.kind {
            ExprKind::MethodCall(_, _, [update], _) | ExprKind::Call(_, [_, update])
                if !self.updates.is_empty() && fn_def_id(cx, call).is_some_and(|method| self.updates.contains(&method)) && !expanded_externally(cx, call.span) =>
                Some(expr_or_init(cx, update.peel_borrows())),
            _ => None,
        }
        .and_then(|update| match update.kind {
            ExprKind::Closure(closure) if let &Body { params: [snapshot], value,  } = cx.tcx.hir_body(closure.body) => Some((update.hir_id, snapshot.pat.hir_id, value)),
            _ => None,
        });
        let scope = |update: HirId, snapshot: HirId, binding: HirId| iter::once(binding).chain(cx.tcx.hir_parent_id_iter(binding)).find(|&parent| parent == snapshot || parent == update);
        let published = |update: HirId, snapshot: HirId, value: &'tcx Expr<'tcx>| {
            let observer = cx.typeck_results().expr_ty_adjusted(value).peel_refs().opt_def_id();
            let input = |source: &Expr<'_>| {
                fn_def_id(cx, source)
                    .filter(|method| method.is_lang_item(cx, LangItem::CloneFn))
                    .and_then(|_| cx.typeck_results().expr_ty(source).peel_refs().opt_def_id())
                    .is_some_and(|owner| observer == Some(owner) || matches!(owner.opt_diag_name(cx), Some(sym::Arc | sym::Rc)))
            };
            iter::successors(Some(value), |value| match value.kind {
                ExprKind::Field(base, _) | ExprKind::Unary(UnOp::Deref, base) | ExprKind::AddrOf(.., base) => Some(base),
                ExprKind::MethodCall(_, base, [], _) | ExprKind::Call(_, [base]) if input(value) => Some(base),
                ExprKind::Path(_)
                    if let Some(binding) = value.res_local_id()
                        && scope(update, snapshot, binding) == Some(update) =>
                    find_binding_init(cx, binding),
                _ => None,
            })
            .last()
            .is_some_and(|base| match (base.res_local_id(), &base.kind) {
                (Some(binding), _) => scope(update, snapshot, binding) != Some(update),
                (None, ExprKind::Path(path)) => matches!(cx.qpath_res(path, base.hir_id), Res::Def(DefKind::Static { .. }, _)),
                (None, _) => false,
            })
        };
        let mut pending = entered.into_iter().collect::<Vec<_>>();
        let mut reached = FxHashSet::default();
        let mut visited = Vec::new();
        iter::repeat(())
            .try_for_each(|()| {
                let (update, snapshot, executed) = pending.pop()?;
                let start = visited.len();
                for_each_expr::<(), _>(cx.tcx, executed, |expr| {
                    visited.push((update, snapshot, expr, fn_def_id(cx, expr)));
                    ControlFlow::Continue(Descend::from(!matches!(expr.kind, ExprKind::Closure(_))))
                })
                .unwrap_or_default();
                pending.extend(
                    visited[start..]
                        .iter()
                        .flat_map(|&(_, _, expr, method)| match (expr.kind, method) {
                            (ExprKind::Call(_, [_, args @ ..]) | ExprKind::MethodCall(_, _, args, _), Some(method)) if self.eager.contains(&method) => args,
                            (ExprKind::Call(callee, _), _) => slice::from_ref(callee),
                            _ => &[],
                        })
                        .map(|argument| expr_or_init(cx, argument.peel_borrows()))
                        .filter_map(|nested| match nested.kind {
                            ExprKind::Closure(closure)
                                if matches!(closure.kind, ClosureKind::Closure) && cx.tcx.hir_parent_id_iter(nested.hir_id).contains(&update) && reached.insert(nested.hir_id) =>
                                Some((update, snapshot, cx.tcx.hir_body(closure.body).value)),
                            _ => None,
                        }),
                );
                Some(())
            })
            .unwrap_or_default();
        visited
            .into_iter()
            .filter_map(|(update, snapshot, expr, method)| match expr.kind {
                ExprKind::MethodCall(segment, receiver, ..) => Some((update, snapshot, expr, method?, receiver, segment.ident.span)),
                ExprKind::Call(_, [receiver, ..]) => Some((update, snapshot, expr, method?, receiver, expr.span)),
                _ => None,
            })
            .filter(|&(update, snapshot, expr, method, receiver, _)| self.effects.contains(&method) && !expanded_externally(cx, expr.span) && published(update, snapshot, receiver))
            .for_each(|(_, _, expr, publish, _, span)| {
                emit(cx, EFFECT_IN_RCU, expr.hir_id, span.source_callsite(), format!("`{}` publishes inside an ArcSwap update that may retry", cx.tcx.item_name(publish)), |diag| {
                    diag.help("publish after the update succeeds, using the snapshot returned by `rcu` to identify the committed change");
                });
            });
    }
}
