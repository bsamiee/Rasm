use core::iter;

use clippy_utils::res::MaybeDef as _;
use clippy_utils::ty::implements_trait;
use clippy_utils::{fn_def_id, sym};
use rustc_attr_ir::lang_items::LangItem;
use rustc_hir::Expr;
use rustc_hir::def_id::DefId;
use rustc_lint::LateContext;
use rustc_middle::ty::{self, AdtDef, CallerBoundsIterator as _, FnSig, GenericArgs, PolyTraitClause, Ty, TyCtxt, TypingEnv, Unnormalized};

use crate::associated_trait;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn result_parts<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> Option<(Ty<'tcx>, Ty<'tcx>)> {
    match ty.kind() {
        ty::Adt(result, args) if result.is_diag_item(cx, sym::Result) => Some((args.type_at(0), args.type_at(1))),
        _ => None,
    }
}

pub(crate) fn pointee<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> Ty<'tcx> {
    let referent = ty.peel_refs();
    match referent.kind() {
        ty::Adt(owner, args)
            if (owner.is_box() || matches!(owner.opt_diag_name(cx), Some(sym::Arc | sym::Rc | sym::Cow)))
                && let Some(inner) = args.types().next() =>
            inner,
        _ => referent,
    }
}

pub(crate) fn is_text<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> bool {
    let text = pointee(cx, ty);
    text.is_str() || text.is_lang_item(cx, LangItem::String)
}

pub(crate) fn is_error<'tcx>(cx: &LateContext<'tcx>, ty: Ty<'tcx>) -> bool { cx.tcx.get_diagnostic_item(sym::Error).is_some_and(|error| implements_trait(cx, pointee(cx, ty), error, &[])) }

pub(crate) fn signature(tcx: TyCtxt<'_>, item: DefId) -> FnSig<'_> {
    tcx.instantiate_bound_regions_with_erased(tcx.normalize_erasing_regions(TypingEnv::non_body_analysis(tcx, item), tcx.fn_sig(item).instantiate_identity()))
}

pub(crate) fn awaited_output(tcx: TyCtxt<'_>, item: DefId) -> Ty<'_> {
    let output = signature(tcx, item).output();
    tcx.get_impl_future_output_ty(output).map_or(output, |future| tcx.normalize_erasing_regions(TypingEnv::non_body_analysis(tcx, item), Unnormalized::new(future)))
}

pub(crate) fn bounds_of<'tcx>(tcx: TyCtxt<'tcx>, item: DefId, param: Ty<'tcx>) -> impl Iterator<Item = PolyTraitClause<'tcx>> {
    tcx.param_env(item).caller_bounds().trait_clauses(tcx).with_self_ty(param).iter()
}

pub(crate) fn iterator_method(cx: &LateContext<'_>, call: &Expr<'_>) -> bool {
    matches!(fn_def_id(cx, call).and_then(|method| associated_trait(cx.tcx, method)).opt_diag_name(cx), Some(sym::Iterator | sym::DoubleEndedIterator))
}

pub(crate) fn uses_global_allocator<'tcx>(cx: &LateContext<'tcx>, owner: AdtDef<'tcx>, arguments: GenericArgs<'tcx>) -> bool {
    iter::zip(&cx.tcx.generics_of(owner.did()).own_params, arguments).any(|(parameter, argument)| {
        if let ty::GenericParamDefKind::Type { has_default: true, .. } = parameter.kind {
            let declared = cx.tcx.type_of(parameter.def_id).instantiate_identity().skip_normalization();
            declared.is_lang_item(cx, LangItem::GlobalAlloc) && argument.expect_ty() == declared
        } else {
            false
        }
    })
}

pub(crate) fn collects_vec<'tcx>(cx: &LateContext<'tcx>, item: Ty<'tcx>, collected: Ty<'tcx>) -> bool {
    matches!(collected.kind(), &ty::Adt(owner, arguments) if owner.is_diag_item(cx, sym::Vec)
        && uses_global_allocator(cx, owner, arguments)
        && cx.tcx.erase_and_anonymize_regions(item) == cx.tcx.erase_and_anonymize_regions(arguments.type_at(0)))
}
