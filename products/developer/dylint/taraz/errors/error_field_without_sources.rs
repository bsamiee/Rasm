use clippy_utils::paths::PathNS;
use clippy_utils::source::walk_span_to_context;
use clippy_utils::sugg::Sugg;
use clippy_utils::sym;
use clippy_utils::ty::implements_trait;
use rustc_hir::Expr;
use rustc_lint::{LateContext, LateLintPass, std_or_core};
use rustc_middle::ty::{self, Ty};

use crate::definitions::path;
use crate::gate::Gate;
use crate::renderings::Recorded;
use crate::report::{emit, suggest};
use crate::types::is_error;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    recorded: Recorded = Recorded::new(tcx),
    report: Gate = Gate::item(tcx, shared.msrv, path(tcx, PathNS::Type, "std::error::Report")),
}; ERROR_FIELD_WITHOUT_SOURCES: "tracing fields formatting an error without preserving its sources");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if self.report.open()
            && let Some((value, call, formatted)) = self.recorded.field(cx, expr)
            && let held = cx.typeck_results().expr_ty(value)
            && is_error(cx, held)
            && (formatted || !matches!(held.peel_refs().kind(), ty::Dynamic(..)))
            && let span = walk_span_to_context(value.span, call.ctxt()).unwrap_or(call)
        {
            let reference = held.is_ref();
            let borrowed = if reference { held } else { Ty::new_imm_ref(cx.tcx, cx.tcx.lifetimes.re_erased, held) };
            let editable = formatted && call.contains(span) && !span.contains(call) && std_or_core(cx) == Some("std");
            let rewritten = (editable && cx.tcx.get_diagnostic_item(sym::Error).is_some_and(|error| implements_trait(cx, borrowed, error, &[]))).then(|| {
                let mut applicability = self.report.applicability();
                let written = Sugg::hir_with_context(cx, value, call.ctxt(), "..", &mut applicability);
                (if reference { written } else { written.addr() }, applicability)
            });
            emit(cx, ERROR_FIELD_WITHOUT_SOURCES, expr.hir_id, span, format!("tracing field records error `{}` outside `Report`", held.peel_refs()), |diag| {
                let help = format!("record `std::error::Report::new(error)` with `%` or `field::display`{}", self.report);
                match rewritten {
                    Some((written, applicability)) => suggest(cx, value.hir_id, diag, span, help, format!("::std::error::Report::new({written})"), applicability),
                    None => {
                        diag.help(help);
                    }
                }
            });
        }
    }
}
