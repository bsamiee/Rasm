use clippy_utils::paths::PathNS;
use clippy_utils::source::walk_span_to_context;
use rustc_attr_ir::RustcVersion;
use rustc_hir::Expr;
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, TyCtxt};

use crate::{Gate, Recorded, emit, is_error, path};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    recorded: Recorded,
    report: Gate,
}

lint!(Pass; ERROR_FIELD_WITHOUT_SOURCES: "tracing fields recording an error outside `std::error::Report`");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>) -> Self { Self { recorded: Recorded::new(tcx), report: Gate::item(tcx, msrv, path(tcx, PathNS::Type, "std::error::Report")) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if self.report.open()
            && let Some((value, call, formatted)) = self.recorded.field(cx, expr)
            && let held = cx.typeck_results().expr_ty(value)
            && is_error(cx, held)
            && (formatted || !matches!(held.peel_refs().kind(), ty::Dynamic(..)))
            && let span = walk_span_to_context(value.span, call.ctxt()).unwrap_or(call)
        {
            emit(cx, ERROR_FIELD_WITHOUT_SOURCES, expr.hir_id, span, format!("tracing field records error `{}` outside `Report`", held.peel_refs()), |diag| {
                diag.help(format!("record `std::error::Report::new(error)` with `%` or `field::display`{}", self.report));
            });
        }
    }
}
