use core::{iter, mem, slice};

use clippy_utils::res::{MaybeQPath as _, MaybeResPath as _};
use clippy_utils::{fn_def_id, get_parent_expr, peel_blocks};
use itertools::Itertools as _;
use rustc_ast::LitKind;
use rustc_data_structures::fx::{FxIndexMap, FxIndexSet};
use rustc_errors::listify;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId, LocalDefIdMap};
use rustc_hir::{BinOpKind, Expr, ExprKind, HirId, PatKind};
use rustc_lint::{LateContext, LateLintPass};

use super::fieldless_local_enum;
use crate::{associated_trait, emit, expanded_externally, exported, fn_item_value, generated, literal_or_const};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct Pass {
    functions: FxIndexMap<DefId, Vec<LocalDefId>>,
    readers: LocalDefIdMap<Option<FxIndexSet<(HirId, HirId)>>>,
}

lint!(default Pass; VARIANT_CONSTANT_FUNCTIONS: "functions that match a fieldless local enum to constants whenever their callers read the results together from the same enum value");

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        match expr.kind {
            ExprKind::Match(scrutinee, arms, _)
                if let Some(keyed) = fieldless_local_enum(typeck.expr_ty_adjusted(scrutinee))
                    && let owner = cx.tcx.hir_enclosing_body_owner(expr.hir_id)
                    && matches!(cx.tcx.def_kind(owner), DefKind::Fn | DefKind::AssocFn)
                    && associated_trait(cx.tcx, owner.to_def_id()).is_none()
                    && !exported(cx, owner)
                    && let body = cx.tcx.hir_body_owned_by(owner)
                    && let [input] = body.params
                    && scrutinee.peel_borrows().res_local_id() == Some(input.pat.hir_id)
                    && peel_blocks(body.value).hir_id == expr.hir_id
                    && !expanded_externally(cx, expr.span)
                    && !generated(cx, expr.hir_id)
                    && !arms.iter().all(|arm| matches!(peel_blocks(arm.body).kind, ExprKind::Lit(literal) if matches!(literal.node, LitKind::Str(..))))
                    && arms.iter().all(|arm| {
                        arm.guard.is_none()
                            && literal_or_const(typeck, peel_blocks(arm.body))
                            && if let PatKind::Or(alternatives) = arm.pat.kind { alternatives } else { slice::from_ref(arm.pat) }
                                .iter()
                                .all(|alternative| matches!(alternative.res(typeck), Res::Def(..)))
                    }) =>
                self.functions.entry(keyed.did()).or_default().push(owner),
            ExprKind::Call(_, [receiver]) | ExprKind::MethodCall(_, receiver, [], _)
                if fieldless_local_enum(typeck.expr_ty_adjusted(receiver)).is_some()
                    && let Some(called) = fn_def_id(cx, expr).and_then(DefId::as_local) =>
            {
                let site = receiver.peel_borrows();
                let read = self.readers.entry(called).or_insert_with(|| Some(FxIndexSet::default()));
                *read = read.take().and_then(|mut sites| {
                    let subject = site.res_local_id().filter(|_| fieldless_local_enum(typeck.expr_ty(site)).is_some())?;
                    let group = iter::successors(Some(expr), |inner| {
                        get_parent_expr(cx, inner).filter(|parent| match parent.kind {
                            ExprKind::Tup(_) | ExprKind::Array(_) | ExprKind::Struct(..) => true,
                            ExprKind::Binary(operator, ..) => !matches!(operator.node, BinOpKind::And | BinOpKind::Or),
                            _ => false,
                        })
                    })
                    .last()?;
                    sites.insert((subject, group.hir_id));
                    Some(sites)
                });
            }
            ExprKind::Path(_) if let Some(named) = fn_item_value(cx, expr).and_then(DefId::as_local) => {
                self.readers.insert(named, None);
            }
            _ => {}
        }
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let tables = mem::take(&mut self.functions)
            .into_iter()
            .filter(|(keyed, functions)| functions.len() > 1 && !expanded_externally(cx, cx.tcx.def_span(*keyed)))
            .filter_map(|(keyed, functions)| Some((keyed.as_local()?, functions)))
            .flat_map(|(keyed, functions)| {
                functions
                    .into_iter()
                    .filter_map(|function| Some((self.readers.remove(&function)??.into_iter().collect_vec(), function)))
                    .into_group_map()
                    .into_values()
                    .filter(|functions| functions.len() > 1)
                    .map(move |functions| (keyed, functions))
            });
        tables
            .filter_map(|(local, functions)| {
                let listed = listify(&functions, |&function| format!("`{}`", cx.tcx.item_name(function)))?;
                Some((local, functions, listed))
            })
            .for_each(|(local, functions, listed)| {
                let name = cx.tcx.item_name(local);
                emit(
                    cx,
                    VARIANT_CONSTANT_FUNCTIONS,
                    cx.tcx.local_def_id_to_hir_id(local),
                    cx.tcx.def_span(local),
                    format!("{listed} always look up constants together for the same `{name}`"),
                    |diag| {
                        diag.span_note(functions.iter().map(|&function| cx.tcx.def_span(function)).collect::<Vec<_>>(), "matched here");
                        diag.help(format!("return the values of {listed} from one match on `{name}`"));
                    },
                );
            });
    }
}
