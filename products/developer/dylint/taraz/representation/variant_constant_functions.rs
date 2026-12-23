use core::{iter, mem};

use clippy_utils::res::{MaybeQPath as _, MaybeResPath as _};
use clippy_utils::{fn_def_id, get_parent_expr, peel_blocks};
use rustc_ast::LitKind;
use rustc_data_structures::fx::{FxIndexMap, FxIndexSet};
use rustc_errors::listify;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId, LocalDefIdMap};
use rustc_hir::{BinOpKind, Expr, ExprKind, HirId};
use rustc_lint::{LateContext, LateLintPass};

use crate::bodies::{fn_item_value, literal_or_const};
use crate::definitions::associated_trait;
use crate::origins::{expanded_externally, exported, generated};
use crate::places::alternatives;
use crate::report::emit;
use crate::types::fieldless_local_enum;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|_, _| Pass {
    functions: FxIndexMap<DefId, Vec<LocalDefId>>,
    readers: LocalDefIdMap<Option<FxIndexSet<(HirId, HirId)>>>,
}; VARIANT_CONSTANT_FUNCTIONS: "functions that match a fieldless local enum to constants whenever their callers read the results together from the same enum value");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let tabulated = match expr.kind {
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
                        arm.guard.is_none() && literal_or_const(typeck, peel_blocks(arm.body)) && alternatives(arm.pat).into_iter().all(|alternative| matches!(alternative.res(typeck), Res::Def(..)))
                    }) =>
                Some((keyed.did(), owner)),
            _ => None,
        };
        tabulated.into_iter().for_each(|(keyed, owner)| self.functions.entry(keyed).or_default().push(owner));

        let called = match expr.kind {
            ExprKind::Call(_, [receiver]) | ExprKind::MethodCall(_, receiver, [], _)
                if fieldless_local_enum(typeck.expr_ty_adjusted(receiver)).is_some()
                    && let Some(called) = fn_def_id(cx, expr).and_then(DefId::as_local) =>
                Some((called, receiver.peel_borrows())),
            _ => None,
        };
        let group = iter::successors(called.map(|_| expr), |inner| {
            get_parent_expr(cx, inner).filter(|parent| match parent.kind {
                ExprKind::Tup(_) | ExprKind::Array(_) | ExprKind::Struct(..) => true,
                ExprKind::Binary(operator, ..) => !matches!(operator.node, BinOpKind::And | BinOpKind::Or),
                _ => false,
            })
        })
        .last();
        called.into_iter().for_each(|(called, site)| {
            let subject = site.res_local_id().filter(|_| fieldless_local_enum(typeck.expr_ty(site)).is_some());
            let read = self.readers.entry(called).or_insert_with(|| Some(FxIndexSet::default()));
            match (read.as_mut(), subject, group) {
                (Some(sites), Some(subject), Some(group)) => _ = sites.insert((subject, group.hir_id)),
                _ => *read = None,
            }
        });

        fn_item_value(cx, expr).and_then(DefId::as_local).into_iter().for_each(|named| {
            self.readers.insert(named, None);
        });
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let tables = mem::take(&mut self.functions)
            .into_iter()
            .filter(|(keyed, functions)| functions.len() > 1 && !expanded_externally(cx, cx.tcx.def_span(*keyed)))
            .filter_map(|(keyed, functions)| Some((keyed.as_local()?, functions)))
            .flat_map(|(keyed, functions)| {
                let mut by_site = FxIndexMap::<_, Vec<_>>::default();
                functions.into_iter().filter_map(|function| Some((self.readers.remove(&function)??.into_iter().collect::<Vec<_>>(), function))).for_each(|(sites, function)| {
                    by_site.entry(sites).or_default().push(function);
                });
                by_site.into_values().filter(|group| group.len() > 1).map(move |group| (keyed, group))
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
