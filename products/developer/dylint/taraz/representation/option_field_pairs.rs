use core::cell::OnceCell;
use core::{iter, mem};

use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::ty::option_arg_ty;
use clippy_utils::{eq_expr_value, peel_blocks, sym};
use itertools::{Either, Itertools as _};
use rustc_ast::LitKind;
use rustc_data_structures::fx::{FxHashMap, FxHashSet, FxIndexMap};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{Expr, ExprKind, Mutability, Pat};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{self, AdtDef};
use rustc_span::Spanned;

use crate::bodies::constructed;
use crate::definitions::{impl_owner, paths};
use crate::origins::exported;
use crate::places::{Access, access, accessed_field, pattern_fields};
use crate::report::emit;
use crate::types::{is_error, is_text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum FieldPair {
    Flag { flag: LocalDefId, value: LocalDefId },
    Outcome { value: LocalDefId, error: LocalDefId },
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|_, _| Pass {
    observed: FxIndexMap<DefId, Vec<(FieldPair, [Option<bool>; 2])>>,
    written: FxHashSet<LocalDefId>,
    serialization: OnceCell<FxHashSet<DefId>>,
};
    REDUNDANT_OPTION_FLAG: "private `bool` fields that every construction sets from whether an `Option` field is `Some`",
    OPTION_FIELDS_AS_RESULT: "private `Option` value and `Option` error field pairs when every construction sets exactly one of them",
);

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn field_pairs(cx: &LateContext<'_>, adt: AdtDef<'_>, serialization: &OnceCell<FxHashSet<DefId>>) -> Vec<(FieldPair, [Option<bool>; 2])> {
            let tcx = cx.tcx;
            let representation = adt.repr();
            let record = tcx.type_of(adt.did()).instantiate_identity().skip_normalization();
            let pinned = adt.did().as_local().is_some_and(|local| exported(cx, local))
                || !representation.rust()
                || representation.packed()
                || representation.align.is_some()
                || iter::chain(tcx.get_diagnostic_item(sym::Default), serialization.get_or_init(|| paths(tcx, PathNS::Type, &["serde::Serialize", "serde::Deserialize"])).iter().copied())
                    .any(|builder| tcx.non_blanket_impls_for_ty(builder, record).next().is_some());
            let declared = if pinned { &[][..] } else { &*adt.non_enum_variant().fields.raw };
            let (flags, options): (Vec<_>, Vec<_>) = declared
                .iter()
                .filter_map(|field| {
                    let field = field.did.as_local()?;
                    let held = cx.tcx.type_of(field).instantiate_identity().skip_normalization();
                    held.is_bool().then_some(Either::Left(field)).or_else(|| option_arg_ty(cx, held).map(|held| Either::Right((field, held))))
                })
                .partition_map(|kind| kind);
            let (errors, values) = options.iter().partition::<Vec<_>, _>(|&&(_, held)| is_error(cx, held) || is_text(cx, held));
            let flags = flags.into_iter().cartesian_product(&options).map(|(flag, &(value, _))| FieldPair::Flag { flag, value });
            let outcomes = values.iter().cartesian_product(&errors).map(|(&&(value, _), &&(error, _))| FieldPair::Outcome { value, error });
            flags.chain(outcomes).map(|pair| (pair, [None; 2])).collect()
        }

        let typeck = cx.typeck_results();
        let (observations, fields) = constructed(typeck, expr)
            .and_then(|(_, fields)| Some((typeck.expr_ty(expr).ty_adt_def()?, fields)))
            .filter(|(adt, _)| adt.is_struct() && adt.did().is_local() && adt.non_enum_variant().fields.len() > 1)
            .map(|(adt, fields)| (self.observed.entry(adt.did()).or_insert_with(|| field_pairs(cx, adt, &self.serialization)), fields))
            .filter(|(pairs, _)| !pairs.is_empty())
            .unzip();
        let fields = fields.into_iter().flatten().map(|(field, value)| (field.did, peel_blocks(value))).collect::<FxHashMap<_, _>>();
        let row = |(first, second): (bool, bool)| [(!first).then_some(second), first.then_some(second)];
        let value_of = |field: LocalDefId| fields.get(&field.to_def_id()).copied();
        let present = |value: &'tcx Expr<'tcx>| constructed(typeck, value).map(|(variant, _)| Some(variant.def_id) == cx.tcx.lang_items().option_some_variant());
        let called = |call: &Expr<'_>| {
            typeck.type_dependent_def_id(call.hir_id).filter(|&method| matches!(impl_owner(cx.tcx, method).opt_diag_name(cx), Some(sym::Option | sym::Result))).map(|method| cx.tcx.item_name(method))
        };
        let source = |value: &'tcx Expr<'tcx>| match value.kind {
            ExprKind::MethodCall(_, source, [], _) if called(value) == Some(sym::ok) => source.peel_borrows(),
            _ => value,
        };
        let observe = |pair: FieldPair| {
            let (FieldPair::Flag { flag: first, value: second } | FieldPair::Outcome { value: first, error: second }) = pair;
            match (pair, value_of(first), value_of(second)) {
                (FieldPair::Flag { .. }, Some(Expr { kind: ExprKind::Lit(Spanned { node: LitKind::Bool(set), .. }), .. }), Some(value)) => present(value).map(|held| row((*set, held))),
                (FieldPair::Flag { .. }, Some(tested @ Expr { kind: ExprKind::MethodCall(_, receiver, [], _), .. }), Some(value))
                    if eq_expr_value(cx, expr.span.ctxt(), receiver.peel_borrows(), source(value)) =>
                    match called(tested) {
                        Some(sym::is_some | sym::is_ok) => Some([Some(false), Some(true)]),
                        Some(sym::is_none | sym::is_err) => Some([Some(true), Some(false)]),
                        _ => None,
                    },
                (FieldPair::Outcome { .. }, Some(value @ Expr { kind: ExprKind::MethodCall(_, succeeded, [], _), .. }), Some(error @ Expr { kind: ExprKind::MethodCall(_, failed, [], _), .. }))
                    if called(value) == Some(sym::ok) && called(error) == Some(sym::err) =>
                    eq_expr_value(cx, expr.span.ctxt(), succeeded, failed).then_some([Some(true), Some(false)]),
                (FieldPair::Outcome { .. }, Some(value), Some(error)) => present(value).zip(present(error)).map(row),
                (FieldPair::Flag { .. } | FieldPair::Outcome { .. }, ..) => None,
            }
        };
        let consistent = |(prior, added): (&mut Option<bool>, Option<bool>)| added.is_none_or(|value| *prior.get_or_insert(value) == value);
        observations.into_iter().for_each(|pairs| pairs.retain_mut(|(pair, observed)| observe(*pair).is_some_and(|states| iter::zip(observed, states).all(consistent))));

        self.written.extend(accessed_field(typeck, expr).and_then(DefId::as_local).filter(|_| match access(cx, expr) {
            Access::Mutated | Access::Assigned(_) => true,
            Access::Copied | Access::Borrowed | Access::Moved => false,
        }));
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        self.written.extend(
            cx.typeck_results
                .into_iter()
                .flat_map(|typeck| pattern_fields(typeck, pat).filter(|(_, bound)| matches!(typeck.pat_ty(bound).kind(), ty::Ref(_, _, Mutability::Mut))).filter_map(|(field, _)| field.as_local())),
        );
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let written = mem::take(&mut self.written);
        let decided = mem::take(&mut self.observed).into_values().flatten().filter_map(|(pair, states)| {
            let (FieldPair::Flag { flag: first, value: second } | FieldPair::Outcome { value: first, error: second }) = pair;
            let [absent, present] = states;
            let mirrored = present?;
            (absent? != mirrored && !written.contains(&first) && !written.contains(&second)).then_some((pair, mirrored))
        });

        let held = |field: LocalDefId| option_arg_ty(cx, cx.tcx.type_of(field).instantiate_identity().skip_normalization());
        let name = |field: LocalDefId| cx.tcx.item_name(field);
        decided.for_each(|(pair, mirrored)| match pair {
            FieldPair::Flag { flag, value } => {
                let (read, flag_name, value_name) = (if mirrored { "is_some" } else { "is_none" }, name(flag), name(value));
                emit(
                    cx,
                    REDUNDANT_OPTION_FLAG,
                    cx.tcx.local_def_id_to_hir_id(flag),
                    cx.tcx.def_span(flag),
                    format!("every construction sets `{}::{flag_name}` to `{value_name}.{read}()`", name(cx.tcx.local_parent(flag))),
                    |diag| {
                        diag.span_note(cx.tcx.def_span(value), format!("`{value_name}` declared here"));
                        diag.help(format!("delete `{flag_name}` and read `{value_name}.{read}()` or match `{value_name}`"));
                    },
                );
            }
            FieldPair::Outcome { value, error } if !mirrored && let Some((succeeded, failed)) = held(value).zip(held(error)) => {
                let (value_name, error_name, outcome) = (name(value), name(error), with_forced_trimmed_paths!(format!("Result<{succeeded}, {failed}>")));
                emit(
                    cx,
                    OPTION_FIELDS_AS_RESULT,
                    cx.tcx.local_def_id_to_hir_id(error),
                    cx.tcx.def_span(error),
                    format!("every construction of `{}` sets exactly one of success `{value_name}` and failure `{error_name}`", name(cx.tcx.local_parent(error))),
                    |diag| {
                        diag.span_note(cx.tcx.def_span(value), format!("`{value_name}` declared here"));
                        diag.help(format!("replace `{value_name}` and `{error_name}` with one `{outcome}` field"));
                    },
                );
            }
            FieldPair::Outcome { .. } => {}
        });
    }
}
