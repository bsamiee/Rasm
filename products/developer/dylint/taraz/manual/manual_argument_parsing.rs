use clippy_utils::paths::PathNS;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};

use crate::{emit, expanded_externally, item_path, paths};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| Pass {
    readers: FxHashSet<DefId> = paths(tcx, PathNS::Value, &["std::env::args", "std::env::args_os"]),
}; MANUAL_ARGUMENT_PARSING: "`std::env::args` and `std::env::args_os` named outside external macro output, which a derived argument parser decodes");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let ExprKind::Path(written) = &expr.kind
            && let Some(reader) = cx.qpath_res(written, expr.hir_id).opt_def_id().filter(|named| self.readers.contains(named))
            && !expanded_externally(cx, expr.span)
        {
            emit(cx, MANUAL_ARGUMENT_PARSING, expr.hir_id, expr.span, format!("`{}` reads process arguments by hand", item_path(cx, reader)), |diag| {
                diag.help("derive `clap::Parser` on the argument record and read it through `Parser::parse` in `main`");
            });
        }
    }
}
