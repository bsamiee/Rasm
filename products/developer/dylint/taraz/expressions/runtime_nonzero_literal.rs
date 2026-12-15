use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::paths::PathNS;
use clippy_utils::source::snippet;
use clippy_utils::{fn_def_id, is_inside_always_const_context};
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};

use crate::{emit, expanded_externally, path};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| Pass {
    new: Option<DefId> = path(tcx, PathNS::Value, "core::num::NonZero::new"),
}; RUNTIME_NONZERO_LITERAL: "`NonZero::new` over a nonzero constant outside a `const` context, refusing at run time a value the compiler checks");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let ExprKind::Call(_, [value]) = expr.kind
            && fn_def_id(cx, expr).is_some_and(|called| Some(called) == self.new)
            && !expanded_externally(cx, expr.span)
            && !is_inside_always_const_context(cx.tcx, expr.hir_id)
            && let Some(Constant::Int(held)) = ConstEvalCtxt::new(cx).eval(value)
            && held != 0
            && let primitive = cx.typeck_results().expr_ty(value)
        {
            let call = snippet(cx, expr.span, "..");
            emit(cx, RUNTIME_NONZERO_LITERAL, expr.hir_id, expr.span, format!("`{call}` refuses at run time a constant the compiler checks"), |diag| {
                diag.help(match held {
                    1 if !primitive.is_signed() => format!("read `NonZero::<{primitive}>::MIN`"),
                    _ => format!("build it in a `const` block, `const {{ {call}.unwrap() }}`"),
                });
            });
        }
    }
}
