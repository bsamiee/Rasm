use clippy_utils::res::MaybeDef as _;
use clippy_utils::{fn_def_id, sym};
use rustc_hir::{Expr, ExprKind, UnOp};
use rustc_lint::LateContext;
use rustc_middle::ty::{AdtDef, Ty};

use crate::definitions::associated_trait;
use crate::types::is_text;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn fieldless_local_enum(held: Ty<'_>) -> Option<AdtDef<'_>> {
    held.peel_refs().ty_adt_def().filter(|adt| adt.is_enum() && adt.did().is_local() && adt.variants().len() > 1 && adt.all_fields().next().is_none())
}

pub(crate) fn text_view<'tcx>(cx: &LateContext<'tcx>, inner: &'tcx Expr<'tcx>) -> Option<&'tcx Expr<'tcx>> {
    let typeck = cx.typeck_results();
    match inner.kind {
        ExprKind::AddrOf(_, _, operand) => Some(operand),
        ExprKind::Unary(UnOp::Deref, operand) if is_text(cx, typeck.expr_ty(operand)) => Some(operand),
        ExprKind::MethodCall(_, receiver, [], _)
            if is_text(cx, typeck.expr_ty(receiver))
                && is_text(cx, typeck.expr_ty(inner))
                && let Some(method) = fn_def_id(cx, inner)
                && (cx.tcx.is_diagnostic_item(sym::string_as_str, method)
                    || matches!(associated_trait(cx.tcx, method).opt_diag_name(cx), Some(sym::AsRef | sym::Borrow | sym::Deref | sym::ToOwned | sym::ToString | sym::From | sym::Into))) =>
            Some(receiver),
        ExprKind::Call(_, [argument])
            if is_text(cx, typeck.expr_ty(argument)) && matches!(fn_def_id(cx, inner).and_then(|method| associated_trait(cx.tcx, method)).opt_diag_name(cx), Some(sym::From | sym::Into)) =>
            Some(argument),
        _ => None,
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod fallback;
mod formatted_tracing_value;
mod manual_reference_impl;
mod manual_variant_array;
mod needless_reference_field;
mod needless_struct;
mod option_field_pairs;
mod restated_constant;
mod single_impl_trait;
mod stringified_uuid;
mod stringly_typed_value;
mod type_alias;
mod untyped_json_access;
mod variant_constant_functions;

rules! { Passes;
    fallback,
    formatted_tracing_value,
    manual_reference_impl,
    manual_variant_array,
    needless_reference_field,
    needless_struct,
    option_field_pairs,
    restated_constant,
    single_impl_trait,
    stringified_uuid,
    stringly_typed_value,
    type_alias,
    untyped_json_access,
    variant_constant_functions,
}
