use core::{iter, mem};

use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::{expr_or_init, fn_def_id, get_parent_expr, is_expr_temporary_value};
use rustc_data_structures::fx::{FxHashMap, FxHashSet, FxIndexMap};
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, HirId, LetStmt, PatKind, Stmt, StmtKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TyCtxt;
use rustc_middle::ty::adjustment::{Adjust, Adjustment};
use rustc_span::{Span, sym};

use crate::{emit, expanded_externally, impl_owner, path, paths, resolve, signature};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    handles: FxHashMap<DefId, &'static str>,
    trackers: FxHashSet<DefId>,
    fresh_tracker: Option<DefId>,
    tracked: FxHashSet<DefId>,
    tracking: FxHashSet<DefId>,
    spawns: FxHashSet<DefId>,
    detach_all: FxHashSet<DefId>,
    observations: FxHashSet<DefId>,
    unowned: FxIndexMap<HirId, (Span, (DefId, &'static str))>,
}

lint!(Pass; DETACHED_TASK: "task and thread handle drops that detach work, and `JoinSet::detach_all` calls");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>) -> Self {
        let tracking = paths(tcx, PathNS::Value, &["tokio_util::task::TaskTracker::track_future"]);
        Self {
            handles: resolve(tcx, PathNS::Type, &[("tokio::task::JoinHandle", "task"), ("std::thread::JoinHandle", "thread")]),
            trackers: tracking.iter().filter_map(|&method| impl_owner(tcx, method).opt_def_id()).collect(),
            fresh_tracker: path(tcx, PathNS::Value, "tokio_util::task::TaskTracker::new"),
            tracked: tracking.iter().filter_map(|&method| signature(tcx, method).output().opt_def_id()).collect(),
            tracking,
            spawns: paths(
                tcx,
                PathNS::Value,
                &["tokio::task::spawn", "tokio::task::spawn_local", "tokio::runtime::Runtime::spawn", "tokio::runtime::Handle::spawn", "tokio::task::LocalSet::spawn_local"],
            ),
            detach_all: paths(tcx, PathNS::Value, &["tokio::task::JoinSet::detach_all"]),
            observations: paths(tcx, PathNS::Value, &["tokio::task::JoinHandle::id", "tokio::task::JoinHandle::is_finished", "std::thread::JoinHandle::is_finished"]),
            unowned: FxIndexMap::default(),
        }
    }

    fn detached(&self, cx: &LateContext<'_>, handle: &Expr<'_>) -> Option<(DefId, &'static str)> {
        let typeck = cx.typeck_results();
        let dropped = typeck.expr_ty(handle).opt_def_id()?;
        let &work = self.handles.get(&dropped)?;
        let origin = expr_or_init(cx, handle);
        let producer = fn_def_id(cx, origin);
        let lacks_owner = |call: &Expr<'_>| {
            matches!(call.kind, ExprKind::MethodCall(_, tracker, ..) | ExprKind::Call(_, [tracker, ..])
                if fn_def_id(cx, tracker.peel_borrows()).is_some_and(|method| self.fresh_tracker == Some(method)))
        };
        let owned = producer.and_then(|method| impl_owner(cx.tcx, method).opt_def_id()).is_some_and(|owner| self.trackers.contains(&owner)) && !lacks_owner(origin)
            || producer.is_some_and(|producer| self.spawns.contains(&producer))
                && matches!(origin.kind, ExprKind::MethodCall(_, receiver, arguments, _) | ExprKind::Call(receiver, arguments)
                if iter::chain([receiver], arguments).any(|operand| {
                    let body = expr_or_init(cx, operand);
                    typeck.expr_ty_adjusted(operand).opt_def_id().is_some_and(|adt| self.tracked.contains(&adt))
                        && !(fn_def_id(cx, body).is_some_and(|method| self.tracking.contains(&method)) && lacks_owner(body))
                }));
        (!owned).then_some((dropped, work))
    }

    fn report(cx: &LateContext<'_>, (dropped, work): (DefId, &'static str), node: HirId, span: Span) {
        emit(cx, DETACHED_TASK, node, span, format!("dropping `{}` detaches its {work}", cx.tcx.def_path_str(dropped)), |diag| {
            diag.help(format!("transfer the {work} to a scope that joins it, or join it through this handle"));
        });
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_stmt(&mut self, cx: &LateContext<'tcx>, statement: &'tcx Stmt<'tcx>) {
        if let StmtKind::Semi(expr) = statement.kind
            && !expanded_externally(cx, statement.span)
            && let Some(handle) = self.detached(cx, expr)
        {
            Self::report(cx, handle, expr.hir_id, expr.span.source_callsite());
        }
    }

    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if let Some(init) = local.init
            && !expanded_externally(cx, local.span.source_callsite())
            && let PatKind::Binding(_, binding, _, None) = local.pat.kind
            && let Some(handle) = self.detached(cx, init)
        {
            _ = self.unowned.insert(binding, (local.span, handle));
        }
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let Some(binding) = expr.res_local_id()
            && self.unowned.contains_key(&binding)
            && !get_parent_expr(cx, expr)
                .and_then(|parent| if matches!(parent.kind, ExprKind::AddrOf(..)) { get_parent_expr(cx, parent) } else { Some(parent) })
                .and_then(|parent| fn_def_id(cx, parent))
                .is_some_and(|method| self.observations.contains(&method))
        {
            _ = self.unowned.swap_remove(&binding);
        }
        if expanded_externally(cx, expr.span) {
            return;
        }
        if let ExprKind::Call(_, [argument]) = expr.kind
            && fn_def_id(cx, expr).is_diag_item(cx, sym::mem_drop)
            && let Some(handle) = self.detached(cx, argument)
        {
            Self::report(cx, handle, expr.hir_id, expr.span);
        }
        if let ExprKind::MethodCall(_, receiver, ..) = expr.kind
            && matches!(cx.typeck_results().expr_adjustments(receiver), [.., Adjustment { kind: Adjust::Borrow(_), .. }])
            && let Some(handle) = self.detached(cx, receiver)
            && is_expr_temporary_value(cx, receiver)
        {
            Self::report(cx, handle, receiver.hir_id, receiver.span.source_callsite());
        }
        if let Some(set) = fn_def_id(cx, expr).filter(|called| self.detach_all.contains(called)).and_then(|called| impl_owner(cx.tcx, called).opt_def_id()) {
            let span = match expr.kind {
                ExprKind::MethodCall(segment, ..) => segment.ident.span.to(expr.span.shrink_to_hi()),
                _ => expr.span,
            };
            emit(cx, DETACHED_TASK, expr.hir_id, span, format!("`{}::detach_all` detaches every task in the set", cx.tcx.def_path_str(set)), |diag| {
                diag.help("join the tasks or call `JoinSet::shutdown` to abort them and wait for their exit");
            });
        }
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        for (binding, (span, handle)) in mem::take(&mut self.unowned) {
            Self::report(cx, handle, binding, span);
        }
    }
}
