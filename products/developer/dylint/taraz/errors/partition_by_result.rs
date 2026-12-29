use core::iter;

use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::ty::get_iterator_item_ty;
use clippy_utils::{fn_def_id, peel_blocks, peel_hir_expr_while, peel_hir_pat_refs, sym};
use rustc_ast::LitKind;
use rustc_attr_ir::lang_items::LangItem;
use rustc_hir::def_id::DefId;
use rustc_hir::{Arm, Expr, ExprKind, HirId, MatchSource, Pat, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::TypeckResults;

use crate::bodies::{fn_item_value, receiver_and_arguments};
use crate::definitions::associated_trait;
use crate::origins::expanded_externally;
use crate::places::pattern_variant;
use crate::report::emit;
use crate::types::result_parts;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(PARTITION_BY_RESULT: "`partition` calls splitting `Result` items by `is_ok`, `is_err`, or an `Ok` or `Err` pattern");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn selector(cx: &LateContext<'_>, method: DefId) -> Option<bool> {
            let name = cx.tcx.opt_associated_item(method)?.opt_name()?;
            (matches!(name, sym::is_ok | sym::is_err) && cx.tcx.inherent_impl_of_assoc(method).opt_impl_ty(cx).is_diag_item(cx, sym::Result)).then_some(name == sym::is_ok)
        }

        fn selects_ok(cx: &LateContext<'_>, typeck: &TypeckResults<'_>, item: HirId, tested: &Expr<'_>) -> Option<bool> {
            let reaches = |operand: &Expr<'_>| {
                peel_hir_expr_while(operand, |inner| match inner.kind {
                    ExprKind::AddrOf(_, _, peeled) | ExprKind::Unary(UnOp::Deref, peeled) => Some(peeled),
                    ExprKind::MethodCall(segment, peeled, [], _)
                        if segment.ident.name == sym::as_ref
                            && typeck.type_dependent_def_id(inner.hir_id).and_then(|method| cx.tcx.inherent_impl_of_assoc(method)).opt_impl_ty(cx).is_diag_item(cx, sym::Result) =>
                        Some(peeled),
                    _ => None,
                })
                .res_local_id()
                    == Some(item)
            };
            let case = |pat: &Pat<'_>| match pat.kind {
                PatKind::TupleStruct(_, fields, _) if fields.iter().all(|field| matches!(field.kind, PatKind::Wild)) => cx
                    .tcx
                    .lang_items()
                    .from_def_id(pattern_variant(cx.tcx, typeck, pat)?)
                    .filter(|lang| matches!(lang, LangItem::ResultOk | LangItem::ResultErr))
                    .map(|lang| lang == LangItem::ResultOk),
                _ => None,
            };
            let answer = |arm: &Arm<'_>| match arm.body.kind {
                ExprKind::Lit(literal)
                    if arm.guard.is_none()
                        && let LitKind::Bool(answer) = literal.node =>
                    Some(answer),
                _ => None,
            };
            let (negations, tested) = iter::successors(Some(peel_blocks(tested)), |inner| match inner.kind {
                ExprKind::Unary(UnOp::Not, operand) => Some(peel_blocks(operand)),
                _ => None,
            })
            .enumerate()
            .last()?;
            match tested.kind {
                ExprKind::MethodCall(_, receiver, [], _) => selector(cx, typeck.type_dependent_def_id(tested.hir_id)?).filter(|_| reaches(receiver)),
                ExprKind::Call(Expr { kind: ExprKind::Path(qpath), hir_id, .. }, [operand]) => selector(cx, typeck.qpath_res(qpath, *hir_id).opt_def_id()?).filter(|_| reaches(operand)),
                ExprKind::Match(scrutinee, [hit, miss], MatchSource::Normal | MatchSource::Postfix)
                    if (matches!(miss.pat.kind, PatKind::Wild) || case(miss.pat).is_some())
                        && let Some((hit_answer, miss_answer)) = answer(hit).zip(answer(miss))
                        && hit_answer != miss_answer
                        && reaches(scrutinee) =>
                    Some(case(hit.pat)? == hit_answer),
                _ => None,
            }
            .map(|selected| selected == negations.is_multiple_of(2))
        }

        if let Some((span, receiver, [predicate])) = receiver_and_arguments(expr)
            && let Some(method) = fn_def_id(cx, expr)
            && associated_trait(cx.tcx, method).is_lang_item(cx, LangItem::Iterator)
            && cx.tcx.item_name(method) == sym::partition
            && let named = fn_item_value(cx, predicate)
            && let Some(ok_first) = named.and_then(|named| selector(cx, named)).or_else(|| {
                match predicate.kind {
                    ExprKind::Closure(closure) => Some((closure.def_id, cx.tcx.hir_body(closure.body))),
                    _ => named.and_then(DefId::as_local).and_then(|local| Some((local, cx.tcx.hir_maybe_body_owned_by(local)?))),
                }
                .and_then(|(owner, body)| match body.params {
                    [item] => selects_ok(cx, cx.tcx.typeck(owner), peel_hir_pat_refs(item.pat).0.hir_id, body.value),
                    _ => None,
                })
            })
            && let Some(item) = get_iterator_item_ty(cx, cx.typeck_results().expr_ty_adjusted(receiver))
            && result_parts(cx, item.peel_refs()).is_some()
            && !expanded_externally(cx, expr.span)
        {
            let help = format!(
                "call `Itertools::partition_result`{}{}",
                if item.is_ref() { " after mapping each borrowed result with `Result::as_ref`" } else { "" },
                if ok_first { " and delete the unwraps after it" } else { ", swap the halves, and delete the unwraps after it" },
            );
            emit(cx, PARTITION_BY_RESULT, expr.hir_id, span.to(expr.span.shrink_to_hi()), "`partition` leaves each half of the results wrapped in `Ok` or `Err`", |diag| {
                _ = diag.help(help);
            });
        }
    }
}
