use rustc_hir::intravisit::FnKind;
use rustc_hir::{Body, FnDecl};
use rustc_lint::{LateContext, LateLintPass};
use rustc_span::Span;
use rustc_span::def_id::LocalDefId;

use crate::{NESTING_LIMIT, deepest, emit, expanded_externally, item_path};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(NESTED_LOGIC: "function bodies nesting closures, branch and arm bodies, and loops past 3 levels");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, _: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let tcx = cx.tcx;
        (!matches!(kind, FnKind::Closure) && !expanded_externally(cx, span)).then(|| deepest(tcx, function)).flatten().filter(|&(levels, _)| levels > NESTING_LIMIT).into_iter().for_each(
            |(levels, deepest)| {
                let name = item_path(cx, function.to_def_id());
                emit(cx, NESTED_LOGIC, tcx.local_def_id_to_hir_id(function), tcx.def_span(function), format!("`{name}` nests logic {levels} levels, restate it as one flat chain"), |diag| {
                    diag.span_note(deepest, "deepest level here");
                });
            },
        );
    }
}
