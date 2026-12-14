use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::{desugar_await, expr_or_init, fn_def_id, peel_blocks, sym};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, TyCtxt};

use crate::{Shared, emit, expanded_externally, paths, result_parts};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    buffers: FxHashSet<DefId>,
    collects: FxHashSet<DefId>,
    join_all: FxHashSet<DefId>,
    single_inputs: FxHashSet<DefId>,
    try_collects: FxHashSet<DefId>,
    process_results: FxHashSet<DefId>,
}

lint!(Pass; SHORT_CIRCUITED_JOIN: "completed native future batches collected into a `Result` that keeps only the first error");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self {
            buffers: paths(tcx, PathNS::Value, &["futures::stream::StreamExt::buffered", "futures::stream::StreamExt::buffer_unordered"]),
            collects: paths(tcx, PathNS::Value, &["futures::stream::StreamExt::collect", "tokio_stream::StreamExt::collect"]),
            join_all: paths(tcx, PathNS::Value, &["futures::future::join_all", "tokio::task::JoinSet::join_all"]),
            single_inputs: paths(tcx, PathNS::Type, &["core::iter::Once", "core::iter::OnceWith", "core::iter::Empty", "core::option::IntoIter", "core::result::IntoIter"]),
            try_collects: paths(tcx, PathNS::Value, &["core::iter::Iterator::try_collect", "itertools::Itertools::try_collect"]),
            process_results: paths(tcx, PathNS::Value, &["itertools::process_results", "itertools::Itertools::process_results"]),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let collect = |method| cx.tcx.is_diagnostic_item(sym::iterator_collect_fn, method);
        let input = |call: &'tcx Expr<'tcx>| match call.kind {
            ExprKind::MethodCall(_, receiver, [], _) | ExprKind::Call(_, [receiver]) => Some(expr_or_init(cx, receiver)),
            _ => None,
        };
        let batch = fn_def_id(cx, expr).and_then(|stop| {
            let iterated = match expr.kind {
                ExprKind::MethodCall(_, iterated, [handler], _) | ExprKind::Call(_, [iterated, handler])
                    if self.process_results.contains(&stop)
                        && let ExprKind::Closure(handler) = handler.kind
                        && let body = cx.tcx.hir_body(handler.body)
                        && let [parameter] = body.params
                        && let consumed = peel_blocks(body.value)
                        && fn_def_id(cx, consumed).is_some_and(collect)
                        && input(consumed).is_some_and(|received| received.res_local_id() == Some(parameter.pat.hir_id)) =>
                    Some(expr_or_init(cx, iterated)),
                _ if collect(stop) || self.try_collects.contains(&stop) => input(expr),
                _ => None,
            }?;
            let vector = if fn_def_id(cx, iterated).and_then(|called| cx.tcx.opt_associated_item(called)?.trait_item_or_self().ok()).is_lang_item(cx, LangItem::IntoIterIntoIter) {
                input(iterated)?
            } else {
                iterated
            };
            Some((stop, vector))
        });
        if !expanded_externally(cx, expr.span)
            && let Some((stop, vector)) = batch
            && result_parts(cx, cx.typeck_results().expr_ty(expr)).is_some_and(|(_, error)| !error.is_privately_uninhabited(cx.tcx, cx.typing_env()))
            && cx.typeck_results().expr_ty(vector).is_diag_item(cx, sym::Vec)
            && let Some(completed) = desugar_await(vector)
            && let Some(producer) = fn_def_id(cx, completed)
            && !matches!(completed.kind, ExprKind::Call(_, [inputs]) if {
                let held = cx.typeck_results().expr_ty(inputs).peel_refs();
                held.opt_diag_name(cx).is_some_and(|name| name == sym::Option || name == sym::Result)
                    || held.opt_def_id().is_some_and(|id| self.single_inputs.contains(&id))
                    || matches!(held.kind(), ty::Array(_, count) if count.try_to_target_usize(cx.tcx).is_some_and(|size| size <= 1))
            })
            && let Some(joined) = match (self.join_all.contains(&producer), self.collects.contains(&producer)) {
                (true, _) => Some(producer),
                (_, true) => input(completed).and_then(|buffered| fn_def_id(cx, buffered)).filter(|buffered| self.buffers.contains(buffered)),
                (false, false) => None,
            }
        {
            emit(
                cx,
                SHORT_CIRCUITED_JOIN,
                expr.hir_id,
                expr.span,
                format!("`{}` over `{}` keeps only the first error of the completed futures", cx.tcx.item_name(stop), cx.tcx.item_name(joined)),
                |diag| {
                    diag.help("collect the results into `validated::Validated<_, _>` and call `.ok()`");
                },
            );
        }
    }
}
