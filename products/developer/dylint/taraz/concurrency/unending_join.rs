use core::iter;
use core::ops::ControlFlow;

use clippy_utils::macros::macro_backtrace;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _, MaybeResPath as _};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{desugar_await, expr_or_init, fn_def_id, peel_hir_expr_while, sym};
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, HirId, LetStmt, Mutability, Node, Pat, PatKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::middle::region::{Scope, ScopeData};
use rustc_middle::ty::{self, TyCtxt, UpvarCapture};

use crate::{Access, Shared, access, emit, expanded_externally, impl_owner, item_path, paths};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    joins: FxHashSet<DefId>,
    join_macros: FxHashSet<DefId>,
    maybe_done: FxHashSet<DefId>,
    drains: FxHashSet<DefId>,
    adapters: FxHashSet<DefId>,
    wrappers: FxHashSet<DefId>,
    senders: FxHashSet<DefId>,
    subscriptions: FxHashSet<DefId>,
    channels: FxHashSet<DefId>,
}

lint!(Pass; UNENDING_JOIN: "joined futures draining a `watch` or `broadcast` stream with a sender that outlives the join");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        let subscriptions = paths(tcx, PathNS::Value, &["tokio::sync::watch::Sender::subscribe", "tokio::sync::broadcast::Sender::subscribe"]);
        Self {
            joins: paths(tcx, PathNS::Value, &["futures::future::join", "futures::future::join3", "futures::future::join4", "futures::future::join5"]),
            join_macros: paths(tcx, PathNS::Macro, &["tokio::join", "futures::join"]),
            maybe_done: paths(tcx, PathNS::Value, &["futures::future::maybe_done", "tokio::macros::support::maybe_done"]),
            drains: paths(
                tcx,
                PathNS::Value,
                &[
                    "futures::stream::StreamExt::collect",
                    "futures::stream::StreamExt::concat",
                    "futures::stream::StreamExt::count",
                    "futures::stream::StreamExt::fold",
                    "futures::stream::StreamExt::for_each",
                    "futures::stream::StreamExt::for_each_concurrent",
                    "futures::stream::StreamExt::unzip",
                    "tokio_stream::StreamExt::fold",
                ],
            ),
            adapters: paths(
                tcx,
                PathNS::Value,
                &[
                    "futures::stream::StreamExt::map",
                    "futures::stream::StreamExt::filter",
                    "futures::stream::StreamExt::filter_map",
                    "futures::stream::StreamExt::inspect",
                    "futures::stream::StreamExt::enumerate",
                    "futures::stream::StreamExt::fuse",
                    "tokio_stream::StreamExt::map",
                    "tokio_stream::StreamExt::filter",
                    "tokio_stream::StreamExt::filter_map",
                ],
            ),
            wrappers: paths(tcx, PathNS::Value, &["tokio_stream::wrappers::WatchStream::new", "tokio_stream::wrappers::WatchStream::from_changes", "tokio_stream::wrappers::BroadcastStream::new"]),
            senders: subscriptions.iter().filter_map(|&method| impl_owner(tcx, method).opt_def_id()).collect(),
            subscriptions,
            channels: paths(tcx, PathNS::Value, &["tokio::sync::watch::channel", "tokio::sync::broadcast::channel"]),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let origin = |operand: &'tcx Expr<'tcx>| {
            peel_hir_expr_while(operand, |part| match part.kind {
                ExprKind::Block(block, None) => block.expr,
                ExprKind::Path(_) => {
                    let init = expr_or_init(cx, part);
                    (init.hir_id != part.hir_id).then_some(init)
                }
                _ => None,
            })
        };
        let _: Option<()> = try {
            let (join, operands, evaluated) = if let Some(future) = desugar_await(expr).map(origin)
                && let ExprKind::Call(_, operands) = future.kind
                && let Some(called) = fn_def_id(cx, future).filter(|called| self.joins.contains(called))
                && !expanded_externally(cx, future.span)
            {
                Some((item_path(cx, called), operands, expr))
            } else if let ExprKind::Call(_, operands) = expr.kind
                && fn_def_id(cx, expr).is_some_and(|called| self.maybe_done.contains(&called))
                && let Some(expansion) = macro_backtrace(expr.span).filter(|expansion| self.join_macros.contains(&expansion.def_id)).last()
                && !expanded_externally(cx, expansion.span)
            {
                let expanded = cx
                    .tcx
                    .hir_parent_iter(expr.hir_id)
                    .filter_map(|(_, node)| if let Node::Expr(parent) = node { Some(parent) } else { None })
                    .take_while(|parent| parent.span.ctxt().outer_expn().is_descendant_of(expansion.expn))
                    .last();
                Some((format!("{}!", cx.tcx.item_name(expansion.def_id)), operands, expanded.unwrap_or(expr)))
            } else {
                None
            }?;
            let typeck = cx.typeck_results();
            let body_owner = cx.tcx.hir_enclosing_body_owner(expr.hir_id);
            let scopes = cx.tcx.region_scope_tree(body_owner);
            let evaluation = Scope { local_id: evaluated.hir_id.local_id, data: ScopeData::Node };
            let inherited = |binding| cx.tcx.closure_captures(body_owner).iter().any(|capture| capture.get_root_variable() == binding);
            let invalidates = |binding: HirId, part: &'tcx Expr<'tcx>| match part.kind {
                ExprKind::Closure(closure) => cx.tcx.closure_captures(closure.def_id).iter().any(|capture| {
                    let captured = capture.place.ty();
                    capture.get_root_variable() == binding
                        && match capture.info.capture_kind {
                            UpvarCapture::ByRef(borrow) => borrow != ty::BorrowKind::Immutable,
                            UpvarCapture::ByUse if cx.type_is_use_cloned_modulo_regions(captured) => false,
                            UpvarCapture::ByUse | UpvarCapture::ByValue => !cx.type_is_copy_modulo_regions(captured),
                        }
                }),
                _ =>
                    part.res_local_id() == Some(binding)
                        && match access(cx, part) {
                            Access::Moved | Access::Assigned(_) | Access::Mutated => true,
                            Access::Copied | Access::Borrowed => false,
                        },
            };
            let stop = |binding: HirId, scope: &'tcx Expr<'tcx>, end: Option<HirId>| {
                for_each_expr_without_closures(scope, |part| if end == Some(part.hir_id) || invalidates(binding, part) { ControlFlow::Break(part.hir_id) } else { ControlFlow::Continue(()) })
            };
            let outlives = |binding: HirId| match typeck.node_type(binding).kind() {
                ty::Ref(_, _, Mutability::Not) => inherited(binding),
                ty::Adt(owner, args) => {
                    let held = if owner.is_box() || matches!(owner.opt_diag_name(cx), Some(sym::Arc | sym::Rc)) { args.type_at(0).opt_def_id() } else { Some(owner.did()) };
                    held.is_some_and(|sender| self.senders.contains(&sender))
                        && (inherited(binding)
                            || cx.tcx.hir_enclosing_body_owner(binding) == body_owner && scopes.var_scope(binding.local_id).is_some_and(|declared| scopes.is_subscope_of(evaluation, declared)))
                        && stop(binding, cx.tcx.hir_body_owned_by(body_owner).value, Some(evaluated.hir_id)) == Some(evaluated.hir_id)
                        && stop(binding, evaluated, None).is_none()
                }
                _ => false,
            };
            let drains = operands.iter().filter_map(|operand| {
                let drain = expr_or_init(cx, operand);
                let method = *self.drains.get(&fn_def_id(cx, drain)?)?;
                let receiver = |call: &'tcx Expr<'tcx>| match call.kind {
                    ExprKind::MethodCall(_, source, ..) | ExprKind::Call(_, [source, ..]) => Some(expr_or_init(cx, source)),
                    _ => None,
                };
                let built = iter::successors(receiver(drain), |source| fn_def_id(cx, source).filter(|adapter| self.adapters.contains(adapter)).and_then(|_| receiver(source))).last()?;
                let subscribed = match built.kind {
                    ExprKind::Call(_, [subscribed]) => Some(subscribed),
                    _ => None,
                }?;
                self.wrappers.get(&fn_def_id(cx, built)?)?;
                let subscribed = expr_or_init(cx, subscribed);
                let held = match subscribed.kind {
                    ExprKind::MethodCall(_, sender, ..) if fn_def_id(cx, subscribed).is_some_and(|subscribe| self.subscriptions.contains(&subscribe)) => {
                        let base = peel_hir_expr_while(sender, |step| match step.kind {
                            ExprKind::Field(base, _) => Some(base),
                            _ => None,
                        });
                        let root = match typeck.expr_ty(base).kind() {
                            ty::Ref(..) => expr_or_init(cx, base).peel_borrows(),
                            _ => base,
                        };
                        match root.res(typeck) {
                            Res::Local(binding) => outlives(binding).then_some(sender.span),
                            Res::Def(DefKind::Static { mutability: Mutability::Not, .. }, _) => Some(sender.span),
                            _ => None,
                        }
                    }
                    ExprKind::Path(_)
                        if let Some(received) = subscribed.res_local_id()
                            && let Ok(
                                [
                                    (_, Node::Pat(&Pat { kind: PatKind::Tuple(&[Pat { kind: PatKind::Binding(_, binding, ..), span, .. }, ..], _), .. })),
                                    (_, Node::LetStmt(&LetStmt { init: Some(init), .. })),
                                ],
                            ) = cx.tcx.hir_parent_iter(received).next_chunk()
                            && fn_def_id(cx, init).is_some_and(|channel| self.channels.contains(&channel)) =>
                        outlives(binding).then_some(span),
                    _ => None,
                }?;
                Some((drain, cx.tcx.item_name(method), typeck.expr_ty(built).opt_def_id()?, held))
            });
            drains.for_each(|(drain, method, stream, held)| {
                emit(cx, UNENDING_JOIN, drain.hir_id, drain.span, format!("`{method}` over `{}` can keep `{join}` pending while a sender remains alive", cx.tcx.item_name(stream)), |diag| {
                    diag.span_note(held, "sender held here")
                        .help(format!("pin the futures, combine any remaining futures, and race `{method}` against them through `futures::future::select` in place of `{join}`"));
                });
            });
        };
    }
}
