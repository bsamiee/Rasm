use clippy_utils::diagnostics::span_lint_hir_and_then;
use rustc_hir::{Item, ItemKind, TyKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;

use crate::expanded_externally;

// --- [SERVICES] ------------------------------------------------------------------------

lint!(TYPE_ALIAS: "type aliases renaming a type every use can write directly");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx Item<'tcx>) {
        if let ItemKind::TyAlias(alias, _, written) = item.kind
            && !matches!(written.kind, TyKind::OpaqueDef(..))
            && !expanded_externally(cx, item.span)
        {
            let target = with_forced_trimmed_paths!(cx.tcx.type_of(item.owner_id).instantiate_identity().skip_normalization().to_string());
            span_lint_hir_and_then(cx, TYPE_ALIAS, item.hir_id(), item.span, format!("`{alias}` renames `{target}`"), |diag| {
                diag.help(format!("write `{target}` at each use and delete `{alias}`"));
            });
        }
    }
}
