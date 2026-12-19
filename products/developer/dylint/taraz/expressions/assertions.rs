use core::fmt::Display;
use core::iter;
use std::path::{self, Path};

use cargo_metadata::{DependencyKind, MetadataCommand};
use clippy_utils::macros::{find_assert_args, find_assert_eq_args, first_node_macro_backtrace};
use clippy_utils::res::MaybeResPath as _;
use clippy_utils::{is_in_test_function, is_inside_always_const_context, sym};
use itertools::{Either, Itertools as _};
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::{CRATE_DEF_ID, DefId};
use rustc_hir::{BinOpKind, CRATE_HIR_ID, Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_span::FileName;

use crate::macros::{assertions, cargo_test_target};
use crate::origins::{expanded_externally, in_test};
use crate::report::emit;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, _| Pass {
    assertions: FxHashSet<DefId> = assertions(tcx),
    test_target: Option<bool> = cargo_test_target(tcx).then_some(true),
};
    ASSERTIONS_OUTSIDE_TESTS:
        "assertion macros outside test and benchmark targets, `const` contexts, `const fn` constructors over `'static` data, and libraries other packages read as a development dependency alone",
    REFLEXIVE_ASSERTION: "test assertions comparing one ordered primitive binding with itself",
);

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let mut calls = first_node_macro_backtrace(cx, expr).peekable();
        let (reflexive, outside) = match (calls.peek().is_some(), self.test_target) {
            (true, _) if is_in_test_function(cx.tcx, expr.hir_id) => (
                calls
                    .find(|call| matches!(cx.tcx.get_diagnostic_name(call.def_id), Some(sym::assert_macro | sym::debug_assert_macro | sym::assert_eq_macro | sym::debug_assert_eq_macro)))
                    .filter(|call| !expanded_externally(cx, call.span)),
                None,
            ),
            (true, test) if test != Some(true) => (
                None,
                calls
                    .find(|call| self.assertions.contains(&call.def_id) && !expanded_externally(cx, call.span))
                    .filter(|_| !in_test(cx.tcx, expr.hir_id) && !is_inside_always_const_context(cx.tcx, expr.hir_id)),
            ),
            _ => (None, None),
        };
        let inputs = outside
            .as_ref()
            .map(|_| cx.tcx.hir_enclosing_body_owner(expr.hir_id))
            .filter(|owner| cx.tcx.is_const_fn(owner.to_def_id()))
            .map(|owner| cx.tcx.fn_sig(owner).instantiate_identity().skip_normalization().skip_binder().inputs());
        let constructor = inputs.is_some_and(|inputs| !inputs.is_empty() && inputs.iter().all(|input| matches!(input.kind(), ty::Ref(region, ..) if region.is_static())));
        let reported = match (outside, constructor, self.test_target) {
            (None, ..) | (Some(_), true, _) => None,
            (Some(call), false, Some(tested)) => (!tested).then_some(call),
            (Some(call), false, None) => {
                let failed = |error: &dyn Display| {
                    emit(cx, ASSERTIONS_OUTSIDE_TESTS, CRATE_HIR_ID, cx.tcx.def_span(CRATE_DEF_ID), error.to_string(), |_| ());
                    true
                };
                let root = cx.tcx.sess.source_map().lookup_source_file(cx.tcx.def_span(CRATE_DEF_ID).lo());
                let local = match &root.name {
                    FileName::Real(real) => real.local_path().map(Path::to_path_buf),
                    _ => None,
                };
                let tested = match local.map(path::absolute).transpose().map(|rooted| (MetadataCommand::new().no_deps().exec(), rooted)) {
                    Err(error) => failed(&error),
                    Ok((Err(error), _)) => failed(&error),
                    Ok((Ok(metadata), rooted)) => {
                        let scoped = |target: &cargo_metadata::Target| rooted.as_deref() == Some(target.src_path.as_std_path());
                        let library = metadata
                            .packages
                            .iter()
                            .flat_map(|package| iter::repeat(package).zip(&package.targets))
                            .find(|&(_, target)| scoped(target) && target.is_lib())
                            .map(|(package, _)| package.manifest_path.parent());
                        metadata.packages.iter().flat_map(|package| &package.targets).any(|target| scoped(target) && target.is_bench())
                            || library.is_some()
                                && metadata
                                    .packages
                                    .iter()
                                    .flat_map(|dependent| &dependent.dependencies)
                                    .filter(|dependency| library == Some(dependency.path.as_deref()))
                                    .map(|dependency| dependency.kind)
                                    .all_equal_value()
                                    == Ok(DependencyKind::Development)
                    }
                };
                (!*self.test_target.insert(tested)).then_some(call)
            }
        };
        reported.into_iter().for_each(|assertion| {
            emit(cx, ASSERTIONS_OUTSIDE_TESTS, expr.hir_id, assertion.span, format!("`{}!` asserts at run time outside a test", cx.tcx.item_name(assertion.def_id)), |diag| {
                diag.help("return a typed error for a failure the input causes, state the invariant in the types, or move the check into a test or a `const` block");
            });
        });
        reflexive
            .and_then(|call| match cx.tcx.get_diagnostic_name(call.def_id) {
                Some(sym::assert_eq_macro | sym::debug_assert_eq_macro) => find_assert_eq_args(cx, expr, call.expn).map(|(left, right, _)| (call, Either::Left((left, right)))),
                _ => find_assert_args(cx, expr, call.expn).map(|(condition, _)| (call, Either::Right(condition))),
            })
            .and_then(|(call, compared)| match compared.map_right(|condition| condition.peel_drop_temps().kind) {
                Either::Left((left, right)) => Some((call, left, right)),
                Either::Right(ExprKind::Binary(op, left, right)) if matches!(op.node, BinOpKind::Eq | BinOpKind::Le | BinOpKind::Ge) => Some((call, left, right)),
                Either::Right(_) => None,
            })
            .filter(|&(_, left, right)| {
                left.res_local_id().is_some_and(|local| right.res_local_id() == Some(local))
                    && matches!(cx.typeck_results().expr_ty(left).peel_refs().kind(), ty::Bool | ty::Char | ty::Int(_) | ty::Uint(_) | ty::Str)
            })
            .into_iter()
            .for_each(|(assertion, ..)| {
                emit(cx, REFLEXIVE_ASSERTION, expr.hir_id, assertion.span, "test assertion compares the same primitive binding on both sides", |diag| {
                    diag.help("compare the result with an expected value from the operation's contract or assert an independent property");
                });
            });
    }
}
