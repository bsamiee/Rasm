use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::paths::PathNS;
use clippy_utils::sym;
use rustc_hir::FnRetTy;
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TyCtxt;
use rustc_middle::ty::print::with_forced_trimmed_paths;

use super::derives;
use crate::{Gate, is_error, path, result_parts, signature};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    report: Gate,
}

lint!(Pass; DEBUG_MAIN_ERROR: "`main` functions returning a `Result` error that `Termination` prints through a derived `Debug`");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, stable: bool) -> Self { Self { report: Gate::item(tcx, stable, path(tcx, PathNS::Type, "std::error::Report")) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_crate(&mut self, cx: &LateContext<'tcx>) {
        if self.report.open()
            && let Some((entry, _)) = cx.tcx.entry_fn(())
            && let Some(main) = entry.as_local()
            && let Some(declaration) = cx.tcx.hir_node_by_def_id(main).fn_decl()
            && let FnRetTy::Return(output) = declaration.output
            && let Some((ok, error)) = result_parts(cx, signature(cx.tcx, entry).output())
            && is_error(cx, error)
            && derives(cx, error, sym::Debug)
        {
            span_lint_hir_and_then(
                cx,
                DEBUG_MAIN_ERROR,
                cx.tcx.local_def_id_to_hir_id(main),
                output.span.source_callsite(),
                with_forced_trimmed_paths!(format!("`Termination` prints `{error}` from `main` through its derived `Debug`")),
                |diag| {
                    diag.help(with_forced_trimmed_paths!(format!("return `Result<{ok}, std::error::Report<{error}>>`{}", self.report)));
                },
            );
        }
    }
}
