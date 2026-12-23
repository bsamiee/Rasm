use core::cell::LazyCell;
use core::fmt::Display;
use core::iter;
use std::path;
use std::rc::Rc;

use cargo_metadata::{DependencyKind, Metadata};
use clippy_utils::macros::{MacroCall, find_assert_args, find_assert_eq_args, first_node_macro_backtrace};
use clippy_utils::res::MaybeResPath as _;
use clippy_utils::{is_in_cfg_test, is_in_test_function, is_inside_always_const_context, sym};
use itertools::Itertools as _;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::{CRATE_DEF_ID, DefId};
use rustc_hir::{BinOpKind, CRATE_HIR_ID, Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_span::{FileName, Symbol};

use crate::origins::{assertions, cargo_test_target, expanded_externally};
use crate::report::emit;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn development_target(cx: &LateContext<'_>, metadata: &cargo_metadata::Result<Metadata>) -> bool {
    let root = cx.tcx.sess.source_map().lookup_source_file(cx.tcx.def_span(CRATE_DEF_ID).lo());
    let local = match &root.name {
        FileName::Real(file) => file.local_path(),
        _ => None,
    };
    let failed = |error: &dyn Display| {
        emit(cx, ASSERTIONS_OUTSIDE_TESTS, CRATE_HIR_ID, cx.tcx.def_span(CRATE_DEF_ID), error.to_string(), |_| ());
        true
    };
    match local.map(path::absolute).transpose().map(|absolute| (metadata, absolute)) {
        Err(error) => failed(&error),
        Ok((Err(error), _)) => failed(&error),
        Ok((Ok(metadata), absolute)) => {
            let absolute = absolute.as_deref();
            let targets = || metadata.packages.iter().flat_map(|package| iter::repeat(package).zip(&package.targets)).filter(move |&(_, target)| absolute == Some(target.src_path.as_std_path()));
            targets().any(|(_, target)| target.is_bench())
                || targets().find(|(_, target)| target.is_lib()).is_some_and(|(library, _)| {
                    metadata
                        .packages
                        .iter()
                        .flat_map(|package| &package.dependencies)
                        .filter(|dependency| dependency.path.as_deref() == library.manifest_path.parent())
                        .map(|dependency| dependency.kind)
                        .all_equal_value()
                        == Ok(DependencyKind::Development)
                })
        }
    }
}

fn reflexive<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>, call: &MacroCall, name: Symbol) -> bool {
    let operators = match name {
        sym::assert_eq_macro | sym::debug_assert_eq_macro => find_assert_eq_args(cx, expr, call.expn).map(|(left, right, _)| (left, right)),
        _ => find_assert_args(cx, expr, call.expn).and_then(|(condition, _)| match condition.peel_drop_temps().kind {
            ExprKind::Binary(op, left, right) if matches!(op.node, BinOpKind::Eq | BinOpKind::Le | BinOpKind::Ge) => Some((left, right)),
            _ => None,
        }),
    };
    operators.is_some_and(|(left, right)| {
        left.res_local_id().is_some_and(|local| right.res_local_id() == Some(local))
            && matches!(cx.typeck_results().expr_ty(left).peel_refs().kind(), ty::Bool | ty::Char | ty::Int(_) | ty::Uint(_) | ty::Str)
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    metadata: Rc<LazyCell<cargo_metadata::Result<Metadata>>> = shared.metadata.clone(),
    assertions: FxHashSet<DefId> = assertions(tcx),
    test_target: Option<bool> = cargo_test_target(tcx).then_some(true),
};
    ASSERTIONS_OUTSIDE_TESTS:
        "assertion macros outside test and benchmark targets, `const` contexts, `const fn` constructors over `'static` data, and libraries other packages read as a development dependency alone",
    REFLEXIVE_ASSERTION: "test assertions comparing one ordered primitive binding with itself",
);

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let tcx = cx.tcx;
        let mut calls = first_node_macro_backtrace(cx, expr).peekable();
        match calls.peek() {
            Some(_) if is_in_test_function(tcx, expr.hir_id) => calls
                .find_map(|call| match tcx.get_diagnostic_name(call.def_id) {
                    Some(name @ (sym::assert_macro | sym::debug_assert_macro | sym::assert_eq_macro | sym::debug_assert_eq_macro)) => Some((call, name)),
                    _ => None,
                })
                .filter(|(call, name)| !expanded_externally(cx, call.span) && reflexive(cx, expr, call, *name))
                .into_iter()
                .for_each(|(assertion, _)| {
                    emit(cx, REFLEXIVE_ASSERTION, expr.hir_id, assertion.span, "test assertion compares the same primitive binding on both sides", |diag| {
                        diag.help("compare the result with an expected value from the operation's contract or assert an independent property");
                    });
                }),
            Some(_) if self.test_target != Some(true) => calls
                .find(|call| self.assertions.contains(&call.def_id) && !expanded_externally(cx, call.span))
                .filter(|_| !is_in_cfg_test(tcx, expr.hir_id) && !is_inside_always_const_context(tcx, expr.hir_id))
                .filter(|_| {
                    let owner = tcx.hir_enclosing_body_owner(expr.hir_id);
                    !tcx.is_const_fn(owner.to_def_id()) || {
                        let inputs = tcx.fn_sig(owner).instantiate_identity().skip_normalization().skip_binder().inputs();
                        inputs.is_empty() || inputs.iter().any(|input| !matches!(input.kind(), ty::Ref(region, ..) if region.is_static()))
                    }
                })
                .filter(|_| !*self.test_target.get_or_insert_with(|| development_target(cx, &self.metadata)))
                .into_iter()
                .for_each(|assertion| {
                    emit(cx, ASSERTIONS_OUTSIDE_TESTS, expr.hir_id, assertion.span, format!("`{}!` asserts at run time outside a test", tcx.item_name(assertion.def_id)), |diag| {
                        diag.help("return a typed error for a failure the input causes, state the invariant in the types, or move the check into a test or a `const` block");
                    });
                }),
            None | Some(_) => (),
        }
    }
}
