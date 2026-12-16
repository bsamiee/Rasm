use core::fmt::Display;
use core::iter;
use std::path::{self, Path};

use cargo_metadata::{DependencyKind, MetadataCommand};
use clippy_utils::is_inside_always_const_context;
use clippy_utils::macros::first_node_macro_backtrace;
use itertools::Itertools as _;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::{CRATE_DEF_ID, DefId};
use rustc_hir::{CRATE_HIR_ID, Expr};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_span::FileName;

use crate::macros::{assertions, cargo_test_target};
use crate::{emit, expanded_externally, in_test};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| Pass {
    assertions: FxHashSet<DefId> = assertions(tcx),
    test_target: Option<bool> = cargo_test_target(tcx).then_some(true),
};
    ASSERTIONS_OUTSIDE_TESTS:
        "assertion macros outside test and benchmark targets, `const` contexts, `const fn` constructors over `'static` data, and libraries other packages read as a development dependency alone",
);

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let call = (self.test_target != Some(true))
            .then(|| first_node_macro_backtrace(cx, expr).find(|call| self.assertions.contains(&call.def_id) && !expanded_externally(cx, call.span)))
            .flatten()
            .filter(|_| !in_test(cx.tcx, expr.hir_id) && !is_inside_always_const_context(cx.tcx, expr.hir_id));
        let inputs = call
            .as_ref()
            .map(|_| cx.tcx.hir_enclosing_body_owner(expr.hir_id))
            .filter(|owner| cx.tcx.is_const_fn(owner.to_def_id()))
            .map(|owner| cx.tcx.fn_sig(owner).instantiate_identity().skip_normalization().skip_binder().inputs());
        let constructor = inputs.is_some_and(|inputs| !inputs.is_empty() && inputs.iter().all(|input| matches!(input.kind(), ty::Ref(region, ..) if region.is_static())));
        let reported = match (call, constructor, self.test_target) {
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
    }
}
