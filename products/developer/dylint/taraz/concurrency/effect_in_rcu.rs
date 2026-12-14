use core::iter;
use core::ops::ControlFlow;

use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::{Descend, for_each_expr};
use clippy_utils::{expr_or_init, find_binding_init, fn_def_id};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{ClosureKind, Expr, ExprKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TyCtxt;
use rustc_span::sym;

use crate::{Shared, emit, expanded_externally, paths};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    updates: FxHashSet<DefId>,
    effects: FxHashSet<DefId>,
    eager: FxHashSet<DefId>,
}

lint!(Pass; EFFECT_IN_RCU: "channel sends and notifications from retryable ArcSwap updates");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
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
        Self { updates, effects, eager }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, call: &'tcx Expr<'tcx>) {
        let _: Option<()> = try {
            (!self.updates.is_empty() && fn_def_id(cx, call).is_some_and(|method| self.updates.contains(&method)) && !expanded_externally(cx, call.span)).then_some(())?;
            let update = match call.kind {
                ExprKind::MethodCall(_, _, [update], _) | ExprKind::Call(_, [_, update]) => Some(expr_or_init(cx, update.peel_borrows())),
                _ => None,
            }?;
            let (snapshot, root) = match update.kind {
                ExprKind::Closure(closure) => {
                    let body = cx.tcx.hir_body(closure.body);
                    match body.params {
                        [snapshot] => Some((snapshot.pat.hir_id, body.value)),
                        _ => None,
                    }
                }
                _ => None,
            }?;
            let update = update.hir_id;
            let scope = |binding| iter::once(binding).chain(cx.tcx.hir_parent_id_iter(binding)).find(|parent| *parent == snapshot || *parent == update);
            let published = |value: &'tcx Expr<'tcx>| {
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
                    ExprKind::Path(_) => value.res_local_id().filter(|&binding| scope(binding) == Some(update)).and_then(|binding| find_binding_init(cx, binding)),
                    _ => None,
                })
                .last()
                .is_some_and(|base| match base.res_local_id() {
                    Some(binding) => scope(binding) != Some(update),
                    None => matches!(&base.kind, ExprKind::Path(path) if cx.qpath_res(path, base.hir_id).opt_def_id().is_some_and(|item| cx.tcx.is_static(item))),
                })
            };
            let mut pending = vec![root];
            let mut reached = FxHashSet::default();
            let _: Option<()> = iter::repeat(()).try_for_each(|()| {
                let executed = pending.pop()?;
                let _: Option<()> = for_each_expr(cx.tcx, executed, |expr| {
                    let method = fn_def_id(cx, expr);
                    let callback = match expr.kind {
                        ExprKind::Call(_, [_, args @ ..]) | ExprKind::MethodCall(_, _, args, _) if method.is_some_and(|method| self.eager.contains(&method)) => args,
                        ExprKind::Call(callee, _) => core::slice::from_ref(callee),
                        _ => &[],
                    };
                    pending.extend(callback.iter().filter_map(|arg| {
                        let nested = expr_or_init(cx, arg.peel_borrows());
                        match nested.kind {
                            ExprKind::Closure(nested_closure)
                                if matches!(nested_closure.kind, ClosureKind::Closure) && cx.tcx.hir_parent_id_iter(nested.hir_id).any(|parent| parent == update) && reached.insert(nested.hir_id) =>
                                Some(cx.tcx.hir_body(nested_closure.body).value),
                            _ => None,
                        }
                    }));
                    let effect = match expr.kind {
                        ExprKind::MethodCall(_, receiver, ..) | ExprKind::Call(_, [receiver, ..]) =>
                            method.filter(|method| self.effects.contains(method) && !expanded_externally(cx, expr.span) && published(receiver)),
                        _ => None,
                    };
                    effect.into_iter().for_each(|publish| {
                        let span = match expr.kind {
                            ExprKind::MethodCall(segment, ..) => segment.ident.span,
                            _ => expr.span,
                        };
                        emit(cx, EFFECT_IN_RCU, expr.hir_id, span.source_callsite(), format!("`{}` publishes inside an ArcSwap update that may retry", cx.tcx.item_name(publish)), |diag| {
                            diag.help("publish after the update succeeds, using the snapshot returned by `rcu` to identify the committed change");
                        });
                    });
                    ControlFlow::Continue(Descend::from(!matches!(expr.kind, ExprKind::Closure(_))))
                });
                Some(())
            });
        };
    }
}
