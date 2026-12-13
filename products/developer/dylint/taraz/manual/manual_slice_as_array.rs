use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::higher::{Range, RangeTy};
use clippy_utils::msrvs::Msrv;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::source::snippet;
use clippy_utils::sugg::Sugg;
use clippy_utils::{eq_expr_value, fn_def_id, get_parent_expr, sym};
use itertools::Either;
use rustc_ast::BinOpKind;
use rustc_attr_ir::RustcVersion;
use rustc_attr_ir::lang_items::LangItem;
use rustc_errors::Applicability;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, Mutability};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, TyCtxt};
use rustc_span::Spanned;

use super::repeatable;
use crate::{associated_trait, emit, expanded_externally, path, result_parts, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    msrv: Msrv,
    whole: [Option<DefId>; 2],
    first: [Option<DefId>; 2],
    last: [Option<DefId>; 2],
    copied: Option<DefId>,
}

lint!(Pass; MANUAL_SLICE_AS_ARRAY: "`try_into` and `try_from` conversions checking a slice's length to view it as an array");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, msrv: Option<RustcVersion>) -> Self {
        let methods = |names: [&str; 2]| names.map(|name| path(tcx, PathNS::Value, name));
        Self {
            msrv: msrv.into(),
            whole: methods(["slice::as_array", "slice::as_mut_array"]),
            first: methods(["slice::first_chunk", "slice::first_chunk_mut"]),
            last: methods(["slice::last_chunk", "slice::last_chunk_mut"]),
            copied: path(tcx, PathNS::Value, "core::option::Option::copied"),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let ExprKind::Call(_, [source]) | ExprKind::MethodCall(_, source, [], _) = expr.kind
            && matches!(fn_def_id(cx, expr).and_then(|method| associated_trait(cx.tcx, method)).opt_diag_name(cx), Some(sym::TryFrom | sym::TryInto))
            && !expanded_externally(cx, expr.span)
            && let typeck = cx.typeck_results()
            && let ty::Ref(_, slice, mutability) = typeck.expr_ty_adjusted(source).kind()
            && slice.is_slice()
            && let Some((target, _)) = result_parts(cx, typeck.expr_ty(expr))
            && let &ty::Array(_, array) = target.peel_refs().kind()
            && let Some(length) = match array.kind() {
                ty::ConstKind::Param(parameter) => Some(Either::Left(cx.tcx.generics_of(typeck.hir_owner).const_param(parameter, cx.tcx).def_id)),
                _ => array.try_to_target_usize(cx.tcx).map(Either::Right),
            }
        {
            let viewed = source.peel_borrows();
            let bounded = match viewed.kind {
                ExprKind::Index(base, index, _)
                    if let &ty::Array(_, capacity) = typeck.expr_ty(base).peel_refs().kind()
                        && (capacity == array || matches!((length, capacity.try_to_target_usize(cx.tcx)), (Either::Right(size), Some(capacity)) if capacity >= size)) =>
                    Range::hir(cx, index).map(|range| (base, range)),
                _ => None,
            };
            let sized = |bound: &Expr<'_>| match length {
                Either::Left(parameter) => bound.basic_res().opt_def_id() == Some(parameter),
                Either::Right(size) => ConstEvalCtxt::new(cx).eval(bound) == Some(Constant::Int(size.into())),
            };
            let borrowed: fn(_) -> _ = match mutability {
                Mutability::Mut => Sugg::mut_addr,
                Mutability::Not => Sugg::addr,
            };
            let (receiver, methods) = match bounded {
                Some((base, Range { ty: RangeTy::OpsTo, end: Some(end), .. })) if sized(end) => (base, self.first),
                Some((base, Range { ty: RangeTy::OpsFrom, start: Some(start), .. }))
                    if let ExprKind::Binary(Spanned { node: BinOpKind::Sub, .. }, total, kept) = start.kind
                        && let ExprKind::MethodCall(_, measured, [], _) = total.kind
                        && fn_def_id(cx, total).is_lang_item(cx, LangItem::SliceLen)
                        && eq_expr_value(cx, expr.span.ctxt(), measured, base)
                        && repeatable(cx, base)
                        && sized(kept) =>
                    (base, self.last),
                Some(_) | None => (viewed, self.whole),
            };
            let available = |member| self.msrv.is_stable_or_const_stable(cx, member) && self.msrv.is_stable(cx, member);
            methods[usize::from(*mutability == Mutability::Mut)].filter(|&member| available(member) && (target.is_ref() || self.copied.is_some_and(available))).into_iter().for_each(|member| {
                let method = cx.tcx.item_name(member);
                let mut applicability = Applicability::MachineApplicable;
                let argument = Sugg::hir_with_context(cx, receiver, expr.span.ctxt(), "..", &mut applicability);
                let argument = if typeck.expr_ty(receiver).is_ref() { argument } else { borrowed(argument) };
                let length = length.map_left(|parameter| snippet(cx, cx.tcx.item_ident(parameter).span, ".."));
                let copied = if target.is_ref() { "" } else { ".copied()" };
                emit(cx, MANUAL_SLICE_AS_ARRAY, expr.hir_id, expr.span, format!("fallible conversion checks the length of `{}` to view it as `{target}`", snippet(cx, viewed.span, "..")), |diag| {
                    match get_parent_expr(cx, expr) {
                        Some(ok) if fn_def_id(cx, ok).is_diag_item(cx, sym::result_ok_method) =>
                            suggest(cx, expr.hir_id, diag, ok.span, format!("call `<[T]>::{method}`"), format!("<[_]>::{method}::<{length}>({argument}){copied}"), applicability),
                        _ => _ = diag.help(format!("call `<[T]>::{method}::<{length}>` and handle `None`")),
                    }
                });
            });
        }
    }
}
