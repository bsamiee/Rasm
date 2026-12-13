use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet_with_context;
use clippy_utils::sugg::Sugg;
use clippy_utils::ty::make_normalized_projection;
use clippy_utils::{fn_def_id, get_parent_expr, is_lint_allowed, sym};
use rustc_attr_ir::RustcVersion;
use rustc_data_structures::fx::FxHashSet;
use rustc_errors::Applicability;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, Mutability};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::layout::{LayoutError, LayoutOf as _};
use rustc_middle::ty::{self, Instance, Ty, TyCtxt};

use crate::manual::uses_global_allocator;
use crate::{Gate, associated_trait, emit, expanded_externally, path, paths, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    adapters: FxHashSet<DefId>,
    chains: FxHashSet<DefId>,
    collect_vec: FxHashSet<DefId>,
    once: Option<DefId>,
}

lint!(Pass;
    CHAINED_VEC_ALLOCATION: "collection of an owned `Vec` chained with more elements into another `Vec`",
    EXPLICIT_ITER_CHAIN_ZIP: "`chain` and `zip` calls on a value converted through `into_iter`, `iter`, or `iter_mut` that `iter::chain` and `iter::zip` convert themselves"
);

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>) -> Self {
        Self {
            adapters: [("core::iter::Iterator::chain", "core::iter::chain"), ("core::iter::Iterator::zip", "core::iter::zip")]
                .into_iter()
                .filter_map(|(method, adapter)| path(tcx, PathNS::Value, method).filter(|_| Gate::item(tcx, msrv, path(tcx, PathNS::Value, adapter)).open()))
                .collect(),
            chains: paths(tcx, PathNS::Value, &["core::iter::chain", "core::iter::Iterator::chain", "itertools::chain"]),
            collect_vec: paths(tcx, PathNS::Value, &["itertools::Itertools::collect_vec"]),
            once: path(tcx, PathNS::Type, "core::iter::Once"),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let (tcx, typeck) = (cx.tcx, cx.typeck_results());
        let called = fn_def_id(cx, expr);
        let standard = |item: DefId| matches!(tcx.crate_name(item.krate), sym::core | sym::alloc | sym::std) && tcx.lookup_stability(item.krate.as_def_id()).is_some();
        let recollected = called.filter(|method| self.chains.contains(method)).and_then(|_| {
            let collected = get_parent_expr(cx, expr)?;
            let (receiver, suffix) = match expr.kind {
                ExprKind::MethodCall(_, receiver, [suffix], _) | ExprKind::Call(_, [receiver, suffix]) => Some((receiver, suffix)),
                _ => None,
            }?;
            let argument = match collected.kind {
                ExprKind::MethodCall(_, argument, [], _) | ExprKind::Call(_, [argument]) => Some(argument),
                _ => None,
            }?;
            let collector = fn_def_id(cx, collected)?;
            let source = match receiver.kind {
                ExprKind::MethodCall(_, converted, [], _) | ExprKind::Call(_, [converted])
                    if fn_def_id(cx, receiver).and_then(|method| associated_trait(tcx, method)).is_diag_item(cx, sym::IntoIterator) =>
                    converted,
                _ => receiver,
            };
            let held = typeck.expr_ty(source);
            let (vector, arguments) = match *held.kind() {
                ty::Adt(vector, arguments) => Some((vector, arguments)),
                _ => None,
            }?;
            (argument.hir_id == expr.hir_id
                && (collector.is_diag_item(cx, sym::iterator_collect_fn) || associated_trait(tcx, collector).is_diag_item(cx, sym::FromIterator) || self.collect_vec.contains(&collector))
                && vector.is_diag_item(cx, sym::Vec)
                && uses_global_allocator(cx, vector, arguments)
                && typeck.expr_adjustments(source).is_empty()
                && tcx.erase_and_anonymize_regions(held) == tcx.erase_and_anonymize_regions(typeck.expr_ty(collected))
                && !matches!(fn_def_id(cx, source).opt_diag_name(cx), Some(sym::vec_new | sym::default_fn))
                && match *typeck.expr_ty(suffix).kind() {
                    ty::Array(..) => true,
                    ty::Adt(owner, args) => owner.is_diag_item(cx, sym::Option) || self.once == Some(owner.did()) || (owner.is_diag_item(cx, sym::Vec) && uses_global_allocator(cx, owner, args)),
                    _ => false,
                }
                && match cx.layout_of(arguments.type_at(0)) {
                    Ok(layout) => !layout.is_zst(),
                    Err(
                        LayoutError::Unknown(_)
                        | LayoutError::SizeOverflow(_)
                        | LayoutError::InvalidSimd { .. }
                        | LayoutError::TooGeneric(_)
                        | LayoutError::NormalizationFailure(..)
                        | LayoutError::ReferencesError(_),
                    ) => true,
                }
                && !expanded_externally(cx, collected.span)
                && !is_lint_allowed(cx, CHAINED_VEC_ALLOCATION, collected.hir_id))
            .then_some(collected)
        });
        if let Some(collection) = recollected {
            emit(cx, CHAINED_VEC_ALLOCATION, collection.hir_id, collection.span, "collecting this chain discards the original `Vec` buffer", |diag| {
                _ = diag.help("extend the original `Vec` with the suffix, preserving operand evaluation order");
            });
        } else if let ExprKind::MethodCall(adapter, converted, [other], _) = expr.kind
            && !expanded_externally(cx, expr.span)
            && called.is_some_and(|called| self.adapters.contains(&called))
            && let ExprKind::MethodCall(conversion, source, [], _) = converted.kind
            && let Some(converting) = fn_def_id(cx, converted)
            && let Some(into_iterator) = tcx.get_diagnostic_item(sym::IntoIterator)
            && let consumes = associated_trait(tcx, converting) == Some(into_iterator)
            && let written = typeck.expr_ty(source)
            && (consumes || standard(converting))
            && (!consumes || !written.has_significant_drop(tcx, cx.typing_env()))
            && let Some((passed, borrow)) = match (conversion.ident.name, written.kind()) {
                (sym::into_iter, _) if consumes && typeck.expr_adjustments(source).is_empty() => Some((written, None)),
                (sym::iter, ty::Ref(_, _, Mutability::Not)) => Some((written, None)),
                (sym::iter, _) if !written.is_ref() => Some((Ty::new_imm_ref(tcx, tcx.lifetimes.re_erased, written), Some(Mutability::Not))),
                (sym::iter_mut, _) if !written.is_ref() => Some((Ty::new_mut_ref(tcx, tcx.lifetimes.re_erased, written), Some(Mutability::Mut))),
                _ => None,
            }
            && tcx
                .lang_items()
                .into_iter_fn()
                .is_some_and(|into_iter| matches!(Instance::try_resolve(tcx, cx.typing_env(), into_iter, tcx.mk_args(&[passed.into()])), Ok(Some(instance)) if standard(instance.def_id())))
            && make_normalized_projection(tcx, cx.typing_env(), into_iterator, sym::IntoIter, [passed])
                .is_some_and(|iterator| tcx.erase_and_anonymize_regions(iterator) == tcx.erase_and_anonymize_regions(typeck.expr_ty(converted)))
        {
            let (ctxt, mut applicability) = (expr.span.ctxt(), Applicability::MaybeIncorrect);
            let shown = Sugg::hir_with_context(cx, source, ctxt, "..", &mut applicability);
            let message = format!("`{}` converts `{shown}` into an iterator only to call `{}`", conversion.ident, adapter.ident);
            let operand = match borrow {
                None => shown,
                Some(Mutability::Not) => shown.addr(),
                Some(Mutability::Mut) => shown.mut_addr(),
            };
            let (other, _) = snippet_with_context(cx, other.span, ctxt, "..", &mut applicability);
            emit(cx, EXPLICIT_ITER_CHAIN_ZIP, expr.hir_id, expr.span, message, |diag| {
                let name = adapter.ident;
                suggest(cx, expr.hir_id, diag, expr.span, format!("call `iter::{name}` with `use core::iter;`"), format!("iter::{name}({operand}, {other})"), applicability);
            });
        }
    }
}
