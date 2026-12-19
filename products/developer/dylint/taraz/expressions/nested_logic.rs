use core::iter;

use itertools::Itertools as _;
use rustc_hir::intravisit::FnKind;
use rustc_hir::{Body, FnDecl};
use rustc_lint::{LateContext, LateLintPass};
use rustc_span::Span;
use rustc_span::def_id::LocalDefId;

use crate::bodies::{NESTING_LIMIT, Nesting, deepest, nesting};
use crate::definitions::item_path;
use crate::origins::expanded_externally;
use crate::report::emit;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(NESTED_LOGIC: "function bodies nesting closures, branch and arm bodies, and loops past 3 levels");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, _: &'tcx Body<'tcx>, span: Span, function: LocalDefId) {
        let tcx = cx.tcx;
        (!matches!(kind, FnKind::Closure) && !expanded_externally(cx, span)).then(|| deepest(tcx, function)).flatten().filter(|&(levels, _)| levels > NESTING_LIMIT).into_iter().for_each(
            |(levels, deepest)| {
                let name = item_path(cx, function.to_def_id());
                let help =
                    iter::once(deepest.hir_id).chain(tcx.hir_parent_id_iter(deepest.hir_id)).tuple_windows().find_map(|(child, parent)| nesting(tcx, child, parent)).map(|structure| match structure {
                        Nesting::Traversal => "express the traversal around the items it visits and the state it carries",
                        Nesting::Decision => "combine decisions over the same values where their evaluations can share a scope",
                        Nesting::Callback => "give the callback the inputs it needs and return the value its caller uses",
                    });
                emit(cx, NESTED_LOGIC, tcx.local_def_id_to_hir_id(function), tcx.def_span(function), format!("`{name}` nests logic {levels} levels"), |diag| {
                    diag.span_note(deepest.span, "deepest level here");
                    help.into_iter().for_each(|help| _ = diag.help(help));
                });
            },
        );
    }
}
