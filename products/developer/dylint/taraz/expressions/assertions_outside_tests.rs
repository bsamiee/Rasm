use core::fmt::Display;
use std::path::{self, Path};

use cargo_metadata::{DependencyKind, MetadataCommand};
use clippy_utils::is_inside_always_const_context;
use clippy_utils::macros::first_node_macro_backtrace;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::{CRATE_DEF_ID, DefId};
use rustc_hir::{CRATE_HIR_ID, Expr};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, TyCtxt};
use rustc_span::FileName;

use crate::macros::{assertions, cargo_test_target};
use crate::{Shared, emit, expanded_externally, in_test};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    assertions: FxHashSet<DefId>,
    test_target: Option<bool>,
}

lint!(Pass; ASSERTIONS_OUTSIDE_TESTS: "assertion macros outside test and benchmark targets, `const` contexts, `const fn` constructors over `'static` data, and libraries other packages read as a development dependency alone");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self { Self { assertions: assertions(tcx), test_target: cargo_test_target(tcx).then_some(true) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if self.test_target != Some(true)
            && let Some(call) = first_node_macro_backtrace(cx, expr).find(|call| self.assertions.contains(&call.def_id) && !expanded_externally(cx, call.span))
            && !in_test(cx.tcx, expr.hir_id)
            && !is_inside_always_const_context(cx.tcx, expr.hir_id)
            && let owner = cx.tcx.hir_enclosing_body_owner(expr.hir_id)
            && !(cx.tcx.is_const_fn(owner.to_def_id()) && {
                let inputs = cx.tcx.fn_sig(owner).instantiate_identity().skip_normalization().skip_binder().inputs();
                !inputs.is_empty() && inputs.iter().all(|input| matches!(input.kind(), ty::Ref(region, ..) if region.is_static()))
            })
            && !*self.test_target.get_or_insert_with(|| {
                let failed = |error: &dyn Display| {
                    emit(cx, ASSERTIONS_OUTSIDE_TESTS, CRATE_HIR_ID, cx.tcx.def_span(CRATE_DEF_ID), error.to_string(), |_| ());
                    true
                };
                let root = cx.tcx.sess.source_map().lookup_source_file(cx.tcx.def_span(CRATE_DEF_ID).lo());
                let local = if let FileName::Real(real) = &root.name { real.local_path().map(Path::to_path_buf) } else { None };
                match local.map(path::absolute).transpose() {
                    Ok(rooted) => MetadataCommand::new().no_deps().exec().map_or_else(
                        |error| failed(&error),
                        |metadata| {
                            let scoped = |target: &cargo_metadata::Target| rooted.as_deref() == Some(target.src_path.as_std_path());
                            let bench = metadata.packages.iter().any(|package| package.targets.iter().any(|target| scoped(target) && target.is_bench()));
                            bench
                                || metadata.packages.iter().find(|package| package.targets.iter().any(|target| scoped(target) && target.is_lib())).is_some_and(|package| {
                                    let mut edges =
                                        metadata.packages.iter().flat_map(|dependent| &dependent.dependencies).filter(|dependency| dependency.path.as_deref() == package.manifest_path.parent());
                                    edges.next().is_some_and(|first| first.kind == DependencyKind::Development && edges.all(|edge| edge.kind == DependencyKind::Development))
                                })
                        },
                    ),
                    Err(error) => failed(&error),
                }
            })
        {
            emit(cx, ASSERTIONS_OUTSIDE_TESTS, expr.hir_id, call.span, format!("`{}!` asserts at run time outside a test", cx.tcx.item_name(call.def_id)), |diag| {
                diag.help("return a typed error for a failure the input causes, state the invariant in the types, or move the check into a test or a `const` block");
            });
        }
    }
}
