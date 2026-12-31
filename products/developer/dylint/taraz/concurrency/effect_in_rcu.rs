use core::ops::ControlFlow;
use core::{iter, slice};

use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::{Descend, for_each_expr};
use clippy_utils::{expr_or_init, find_binding_init, fn_def_id, peel_hir_expr_while};
use itertools::Itertools as _;
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashSet;
use rustc_data_structures::smallvec::SmallVec;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{Body, ClosureKind, Expr, ExprKind, HirId, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_span::{Span, sym};

use crate::bodies::parameter_of;
use crate::definitions::paths;
use crate::origins::expanded_externally;
use crate::report::emit;
use crate::types::called_once;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn published<'tcx>(cx: &LateContext<'tcx>, update: HirId, snapshot: HirId, value: &'tcx Expr<'tcx>) -> bool {
    let scope = |binding: HirId| iter::once(binding).chain(cx.tcx.hir_parent_id_iter(binding)).find(|&parent| parent == snapshot || parent == update);
    let observer = cx.typeck_results().expr_ty_adjusted(value).peel_refs().opt_def_id();
    let input = |source: &Expr<'_>| {
        fn_def_id(cx, source)
            .filter(|method| method.is_lang_item(cx, LangItem::CloneFn))
            .and_then(|_| cx.typeck_results().expr_ty(source).peel_refs().opt_def_id())
            .is_some_and(|owner| observer == Some(owner) || matches!(owner.opt_diag_name(cx), Some(sym::Arc | sym::Rc)))
    };
    let base = peel_hir_expr_while(value, |value| match value.kind {
        ExprKind::Field(base, _) | ExprKind::Unary(UnOp::Deref, base) | ExprKind::AddrOf(.., base) => Some(base),
        ExprKind::MethodCall(_, base, [], _) | ExprKind::Call(_, [base]) if input(value) => Some(base),
        ExprKind::Path(_)
            if let Some(binding) = value.res_local_id()
                && scope(binding) == Some(update) =>
            find_binding_init(cx, binding),
        _ => None,
    });
    match (base.res_local_id(), &base.kind) {
        (Some(binding), _) => scope(binding) != Some(update),
        (None, ExprKind::Path(path)) => matches!(cx.qpath_res(path, base.hir_id), Res::Def(DefKind::Static { .. }, _)),
        (None, _) => false,
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, _| {
    let updates = paths(tcx, PathNS::Value, &["arc_swap::ArcSwapAny::rcu"]);
} Pass {
    effects: FxHashSet<DefId> = match updates.len() {
        0 => FxHashSet::default(),
        _ => paths(
            tcx,
            PathNS::Value,
            &[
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
            ],
        ),
    },
    updates: FxHashSet<DefId> = updates,
}; EFFECT_IN_RCU: "sends and notifications to shared observers from an `ArcSwapAny::rcu` callback");

impl Pass {
    fn effects<'tcx>(&self, cx: &LateContext<'tcx>, (update, snapshot, root): (HirId, HirId, &'tcx Expr<'tcx>)) -> impl Iterator<Item = (&'tcx Expr<'tcx>, DefId, Span)> {
        let mut pending = vec![root];
        let mut reached = FxHashSet::default();
        iter::from_fn(move || {
            let executed = pending.pop()?;
            let mut effects = SmallVec::<[_; 4]>::new();
            for_each_expr::<(), _>(cx.tcx, executed, |expr| {
                let method = fn_def_id(cx, expr);
                let site = match expr.kind {
                    ExprKind::MethodCall(segment, receiver, ..) => Some((segment.ident.span, receiver)),
                    ExprKind::Call(_, [receiver, ..]) => Some((expr.span, receiver)),
                    _ => None,
                };
                let published = method
                    .filter(|publish| self.effects.contains(publish))
                    .zip(site)
                    .filter(|(_, (_, receiver))| !expanded_externally(cx, expr.span) && published(cx, update, snapshot, receiver))
                    .map(|(publish, (span, _))| (expr, publish, span));
                effects.extend(published);
                pending.extend(Self::called_closures(cx, update, expr, method).filter_map(|(closure, body)| reached.insert(closure).then_some(body)));
                ControlFlow::Continue(Descend::from(!matches!(expr.kind, ExprKind::Closure(_))))
            })
            .unwrap_or_default();
            Some(effects)
        })
        .flatten()
    }

    fn called_closures<'tcx>(cx: &LateContext<'tcx>, update: HirId, expr: &'tcx Expr<'tcx>, method: Option<DefId>) -> impl Iterator<Item = (HirId, &'tcx Expr<'tcx>)> {
        let eager = matches!(method.and_then(|item| cx.tcx.inherent_impl_of_assoc(item)).opt_impl_ty(cx).opt_diag_name(cx), Some(sym::Option | sym::Result));
        let invoked = match expr.kind {
            ExprKind::Call(_, [_, args @ ..]) | ExprKind::MethodCall(_, _, args, _) if eager => args,
            ExprKind::Call(callee, _) => slice::from_ref(callee),
            _ => &[],
        };
        invoked.iter().filter_map(move |argument| {
            let nested = expr_or_init(cx, argument.peel_borrows());
            match nested.kind {
                ExprKind::Closure(closure)
                    if matches!(closure.kind, ClosureKind::Closure)
                        && cx.tcx.hir_parent_id_iter(nested.hir_id).contains(&update)
                        && (!eager || parameter_of(cx, expr, argument).is_some_and(|(callee, param)| called_once(cx.tcx, callee, param))) =>
                    Some((nested.hir_id, cx.tcx.hir_body(closure.body).value)),
                _ => None,
            }
        })
    }
}

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, call: &'tcx Expr<'tcx>) {
        let entered = match call.kind {
            ExprKind::MethodCall(_, _, [update], _) | ExprKind::Call(_, [_, update])
                if !self.updates.is_empty() && fn_def_id(cx, call).is_some_and(|method| self.updates.contains(&method)) && !expanded_externally(cx, call.span) =>
                Some(expr_or_init(cx, update.peel_borrows())),
            _ => None,
        }
        .and_then(|update| match update.kind {
            ExprKind::Closure(closure) if let &Body { params: [snapshot], value } = cx.tcx.hir_body(closure.body) => Some((update.hir_id, snapshot.pat.hir_id, value)),
            _ => None,
        });
        let pass = &*self;
        entered.into_iter().flat_map(|scope| pass.effects(cx, scope)).for_each(|(expr, publish, span)| {
            emit(cx, EFFECT_IN_RCU, expr.hir_id, span.source_callsite(), format!("`{}` publishes inside an ArcSwap update that may retry", cx.tcx.item_name(publish)), |diag| {
                diag.help("publish after the update succeeds, using the snapshot returned by `rcu` to identify the committed change");
            });
        });
    }
}
