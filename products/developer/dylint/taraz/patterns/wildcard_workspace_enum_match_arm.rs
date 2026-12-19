use core::convert::identity;
use core::iter;
use core::ops::ControlFlow;

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::macros::matching_root_macro_call;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _, MaybeResPath as _};
use clippy_utils::visitors::{Descend, for_each_expr_without_closures};
use clippy_utils::{expr_or_init, fn_def_id, is_refutable, is_wild, peel_blocks, peel_hir_expr_refs, peel_hir_pat_refs, sym};
use itertools::{Either, Itertools as _};
use rustc_ast::LitKind;
use rustc_attr_ir::LangItem;
use rustc_data_structures::fx::{FxBuildHasher, FxHashSet};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::pat_util::EnumerateAndAdjustIterator as _;
use rustc_hir::{Arm, BinOpKind, Expr, ExprKind, HirId, LetStmt, MatchSource, Pat, PatExpr, PatExprKind, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{AdtDef, Ty, TypeckResults};
use rustc_span::{Span, Spanned, Symbol};

use crate::bodies::constructed;
use crate::definitions::paths;
use crate::origins::{expanded_externally, workspace_def};
use crate::places::{alternatives, pattern_fields, pattern_variant};
use crate::report::emit;
use crate::types::{is_error, result_parts};

// --- [MODELS] --------------------------------------------------------------------------

enum Pattern<'tcx> {
    Variant { adt: AdtDef<'tcx>, variant: DefId, required: bool },
    Scalar(Ty<'tcx>, Constant),
    CatchAll(Span, Option<usize>),
}

impl Pattern<'_> {
    const fn variant(&self) -> Option<DefId> {
        match *self {
            Self::Variant { variant, .. } => Some(variant),
            Self::Scalar(..) | Self::CatchAll(..) => None,
        }
    }

    fn held(self, shared: bool) -> Option<Self> {
        match self {
            Self::Variant { adt, variant, required } => Some(Self::Variant { adt, variant, required: required && shared }),
            Self::Scalar(..) => None,
            Self::CatchAll(..) => Some(self),
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| Pass {
    contains: FxHashSet<DefId> = paths(
        tcx,
        PathNS::Value,
        &["slice::contains", "alloc::collections::VecDeque::contains", "std::collections::HashSet::contains", "alloc::collections::BTreeSet::contains"],
    ),
}; WILDCARD_WORKSPACE_ENUM_MATCH_ARM: "`match` catch-all arms short of relaying an error unchanged, `if .. else` variant tests, \
    and `matches!` and `let .. else` patterns that send each workspace enum variant they leave unnamed to one branch");

// --- [OPERATIONS] ----------------------------------------------------------------------

fn workspace_enum<'tcx>(cx: &LateContext<'tcx>, held: Ty<'tcx>) -> Option<AdtDef<'tcx>> { held.peel_refs().ty_adt_def().filter(|&adt| adt.is_enum() && owned_enum(cx, adt)) }

fn owned_enum(cx: &LateContext<'_>, adt: AdtDef<'_>) -> bool { !matches!(adt.opt_diag_name(cx), Some(sym::Option | sym::Result)) && workspace_def(cx, adt.did()) }

fn has_enum_constants(typeck: &TypeckResults<'_>, root: &Pat<'_>) -> bool {
    !root.walk_short(|pat| !(matches!(pat.res(typeck), Res::Def(DefKind::Const | DefKind::AssocConst, _)) && typeck.pat_ty(pat).peel_refs().is_enum()))
}

fn shape<'tcx>(cx: &LateContext<'tcx>, position: &[Either<DefId, usize>], required: bool, pat: &'tcx Pat<'tcx>) -> Vec<(Vec<Either<DefId, usize>>, Pattern<'tcx>)> {
    let typeck = cx.typeck_results();
    let stepped = |step: Either<DefId, usize>| [position, &[step]].concat();
    match pat.kind {
        PatKind::Wild | PatKind::Binding(.., None) => vec![(position.to_vec(), Pattern::CatchAll(pat.span, None))],
        PatKind::Binding(.., Some(inner)) | PatKind::Ref(inner, ..) => shape(cx, position, required, inner),
        PatKind::Deref(inner) => shape(cx, position, false, inner),
        PatKind::Or(alternatives) => {
            let shaped = alternatives.iter().map(|alternative| shape(cx, position, required, alternative)).collect_vec();
            let counted = shaped
                .iter()
                .enumerate()
                .flat_map(|(index, parts)| iter::repeat(index).zip(parts))
                .filter_map(|(index, (scope, part))| Some((index, scope, part.variant()?)))
                .unique()
                .map(|(_, scope, variant)| (scope, variant))
                .counts();
            let fixed = shaped.iter().flatten().map(|(scope, part)| part.variant().is_some_and(|variant| counted.get(&(scope, variant)) == Some(&alternatives.len()))).collect_vec();
            shaped.into_iter().flatten().zip(fixed).filter_map(|((scope, part), kept)| Some((scope, part.held(kept)?))).collect()
        }
        PatKind::Tuple(fields, rest) => {
            let arity = typeck.pat_ty(pat).tuple_fields().len();
            fields
                .iter()
                .enumerate_and_adjust(arity, rest)
                .flat_map(|(index, field)| shape(cx, &stepped(Either::Right(index)), required, field))
                .chain(
                    rest.as_opt_usize().into_iter().flat_map(|skipped| skipped..skipped + arity - fields.len()).map(|index| (stepped(Either::Right(index)), Pattern::CatchAll(pat.span, Some(index)))),
                )
                .collect()
        }
        PatKind::Expr(expression @ PatExpr { kind: PatExprKind::Lit { .. }, .. })
            if required && let Some(value @ (Constant::Bool(_) | Constant::Char(_) | Constant::Int(_))) = ConstEvalCtxt::new(cx).eval_pat_expr(expression) =>
            vec![(position.to_vec(), Pattern::Scalar(typeck.pat_ty(pat), value))],
        PatKind::Expr(_) | PatKind::Struct(..) | PatKind::TupleStruct(..) => iter::chain(
            typeck
                .pat_ty(pat)
                .peel_refs()
                .ty_adt_def()
                .filter(|adt| adt.is_enum())
                .zip(pattern_variant(cx.tcx, typeck, pat))
                .map(|(adt, variant)| (position.to_vec(), Pattern::Variant { adt, variant, required })),
            pattern_fields(typeck, pat).flat_map(|(field, inner)| shape(cx, &stepped(Either::Left(field)), required, inner)),
        )
        .collect(),
        PatKind::Missing | PatKind::Never | PatKind::Guard(..) | PatKind::Range(..) | PatKind::Slice(..) | PatKind::Err(_) => Vec::new(),
    }
}

fn named<'tcx>(cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) -> Option<(Symbol, usize)> {
    (!has_enum_constants(cx.typeck_results(), pat)).then_some(())?;
    shape(cx, &[], true, pat)
        .into_iter()
        .filter_map(|(position, part)| match part {
            Pattern::Variant { adt, variant, .. } if owned_enum(cx, adt) && !adt.variant_list_has_applicable_non_exhaustive() => Some(((position, adt), variant)),
            Pattern::Variant { .. } | Pattern::Scalar(..) | Pattern::CatchAll(..) => None,
        })
        .into_grouping_map_with_hasher(FxBuildHasher)
        .collect::<FxHashSet<_>>()
        .into_iter()
        .filter_map(|((_, adt), variants)| (variants.len() < adt.variants().len()).then(|| (cx.tcx.item_name(adt.did()), variants.len())))
        .max_by_key(|&(_, count)| count)
}

fn report(cx: &LateContext<'_>, node: HirId, span: Span, message: String) {
    emit(cx, WILDCARD_WORKSPACE_ENUM_MATCH_ARM, node, span, message, |diag| {
        diag.help("name each variant in a `match`, join variants that share a branch with an or-pattern, and keep a binding with `name @ (A | B)`");
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let literal = |body: &Expr<'_>| match peel_blocks(body).kind {
            ExprKind::Lit(Spanned { node: LitKind::Bool(value), .. }) => Some(value),
            _ => None,
        };
        let relaying = |arm: &'tcx Arm<'tcx>, error: Option<Ty<'tcx>>| {
            let body = peel_blocks(arm.body);
            match (arm.pat.kind, body.kind) {
                (PatKind::Binding(_, binding, _, None), ExprKind::Match(Expr { kind: ExprKind::Call(_, [held]), .. }, _, MatchSource::TryDesugar(_))) => held.res_local_id() == Some(binding),
                (PatKind::Binding(_, binding, _, None), ExprKind::Call(wrapper, [held])) if matches!(wrapper.res(typeck), Res::Def(DefKind::Ctor(..), _)) && is_error(cx, typeck.expr_ty(body)) =>
                    held.res_local_id() == Some(binding),
                (PatKind::Binding(_, binding, _, None), _) => body.res_local_id() == Some(binding),
                (PatKind::TupleStruct(_, [Pat { kind: PatKind::Binding(_, binding, _, None), .. }], _), _)
                    if pattern_variant(cx.tcx, typeck, arm.pat).is_lang_item(cx, LangItem::ResultErr)
                        && result_parts(cx, typeck.expr_ty(body)).is_some_and(|(_, produced)| error == Some(produced)) =>
                    constructed(typeck, body)
                        .and_then(|(variant, mut fields)| variant.def_id.is_lang_item(cx, LangItem::ResultErr).then_some(fields.next()).flatten())
                        .is_some_and(|(_, value)| value.res_local_id() == Some(*binding)),
                _ => false,
            }
        };
        let variant = |written: &'tcx Expr<'tcx>| {
            workspace_enum(cx, typeck.expr_ty(written)).filter(|adt| !adt.variant_list_has_applicable_non_exhaustive() && constructed(typeck, written).is_some()).map(|adt| cx.tcx.item_name(adt.did()))
        };
        match expr.kind {
            ExprKind::Match(_, [arm, ..], MatchSource::Normal)
                if let Some(call) = matching_root_macro_call(cx, expr.span, sym::matches_macro)
                    && !expanded_externally(cx, call.span)
                    && let Some((name, 2..)) = named(cx, arm.pat) =>
                report(cx, expr.hir_id, call.span, format!("`matches!` sends each `{name}` variant it leaves unnamed to `false`")),
            ExprKind::Match(_, [others @ .., last], MatchSource::Normal)
                if is_wild(last.pat)
                    && let Some(tail) = literal(last.body)
                    && others.iter().all(|arm| literal(arm.body) == Some(!tail) && (others.len() == 1 || arm.guard.is_none())) => {}
            ExprKind::Match(scrutinee, arms, MatchSource::Normal) if !expanded_externally(cx, expr.span) && !arms.iter().any(|arm| has_enum_constants(typeck, arm.pat)) => {
                let held = typeck.expr_ty(scrutinee);
                let error = result_parts(cx, held).map(|(_, error)| error);
                let raised = is_error(cx, held) || error.is_some_and(|error| is_error(cx, error));
                let catch_all = |arm: &Arm<'_>| matches!((peel_hir_pat_refs(arm.pat).0.kind, arm.guard), (PatKind::Binding(.., None), _) | (PatKind::Wild, None));
                let covered = arms
                    .iter()
                    .filter(|arm| arm.guard.is_none())
                    .flat_map(|arm| alternatives(arm.pat))
                    .map(|alternative| peel_hir_pat_refs(alternative).0)
                    .filter(|pat| pattern_fields(typeck, pat).all(|(_, field)| !is_refutable(cx, field)))
                    .filter_map(|pat| pattern_variant(cx.tcx, typeck, pat))
                    .collect::<FxHashSet<_>>();
                let single = workspace_enum(cx, held)
                    .filter(|&adt| !arms.iter().all(catch_all) && adt.variants().iter().filter(|candidate| !covered.contains(&candidate.def_id)).count() == 1)
                    .and_then(|_| arms.iter().rfind(|arm| catch_all(arm)))
                    .map(|arm| arm.hir_id);
                let parts = arms
                    .iter()
                    .filter(|arm| single != Some(arm.hir_id) && !(raised && relaying(arm, error)))
                    .enumerate()
                    .flat_map(|(index, arm)| shape(cx, &[], true, arm.pat).into_iter().map(move |(position, part)| (index, arm, position, part)))
                    .collect_vec();
                let (named, caught): (Vec<_>, Vec<_>) = parts
                    .iter()
                    .filter_map(|(index, arm, position, part)| match part {
                        &Pattern::Variant { adt, .. } if owned_enum(cx, adt) => Some(Either::Left((index, position, adt))),
                        &Pattern::CatchAll(span, skipped) if arm.guard.is_none() && !(position.is_empty() && !is_wild(arm.pat) && alternatives(arm.pat).into_iter().any(is_wild)) =>
                            Some(Either::Right((index, position, span, skipped))),
                        Pattern::Variant { .. } | Pattern::CatchAll(..) | Pattern::Scalar(..) => None,
                    })
                    .partition_map(identity);
                let disjoint = parts
                    .iter()
                    .array_combinations()
                    .filter_map(|[(left, _, left_scope, left_part), (right, _, right_scope, right_part)]| match (left_part, right_part) {
                        (Pattern::Variant { adt, variant: picked, required: true }, Pattern::Variant { adt: owner, variant: selected, required: true })
                            if left_scope == right_scope && adt == owner && picked != selected =>
                            Some([(left, right), (right, left)]),
                        (Pattern::Scalar(ty, value), Pattern::Scalar(other_ty, other)) if left_scope == right_scope && ty == other_ty && value != other => Some([(left, right), (right, left)]),
                        (Pattern::Variant { .. } | Pattern::Scalar(..) | Pattern::CatchAll(..), Pattern::Variant { .. } | Pattern::Scalar(..) | Pattern::CatchAll(..)) => None,
                    })
                    .flatten()
                    .collect::<FxHashSet<_>>();
                caught
                    .into_iter()
                    .filter_map(|(index, position, span, skipped)| {
                        named
                            .iter()
                            .filter(|&&(other, scope, _)| scope.starts_with(position) && (index == other || !disjoint.contains(&(index, other))))
                            .try_fold(None, |first, &(.., adt)| (!adt.variant_list_has_applicable_non_exhaustive()).then_some(first.or(Some(adt))))?
                            .map(|adt| (cx.tcx.item_name(adt.did()), span, skipped))
                    })
                    .for_each(|(name, span, skipped)| {
                        report(
                            cx,
                            expr.hir_id,
                            span,
                            skipped.map_or_else(
                                || format!("catch-all pattern covers each `{name}` variant the other arms leave unnamed"),
                                |field| format!("`..` covers each `{name}` variant of field {field} the other arms leave unnamed"),
                            ),
                        );
                    });
            }
            ExprKind::If(condition, then, Some(otherwise))
                if !expanded_externally(cx, expr.span)
                    && !matches!((condition.peel_drop_temps().kind, literal(then).zip(literal(otherwise))), (ExprKind::Let(_), Some((kept, other))) if kept != other) =>
            {
                let contains = |test: &Expr<'_>| fn_def_id(cx, test).is_some_and(|called| self.contains.contains(&called));
                let found = |test: &Expr<'_>, name: Option<Symbol>| name.map_or(ControlFlow::Continue(Descend::No), |name| ControlFlow::Break((name, test.span.source_callsite())));
                let tested = for_each_expr_without_closures(condition, |test| match test.kind {
                    ExprKind::DropTemps(_) | ExprKind::Unary(UnOp::Not, _) | ExprKind::Binary(Spanned { node: BinOpKind::And | BinOpKind::Or, .. }, ..) => ControlFlow::Continue(Descend::Yes),
                    ExprKind::Binary(Spanned { node: BinOpKind::Eq | BinOpKind::Ne, .. }, left, right) => found(test, [right, left].into_iter().find_map(variant)),
                    ExprKind::Let(bound) if let Some((name, _)) = named(cx, bound.pat) => found(test, Some(name)),
                    ExprKind::Match(_, [arm, ..], MatchSource::Normal)
                        if matching_root_macro_call(cx, test.span, sym::matches_macro).is_some()
                            && let Some((name, 1)) = named(cx, arm.pat) =>
                        found(test, Some(name)),
                    ExprKind::MethodCall(_, receiver, [argument], _)
                        if contains(test)
                            && let ExprKind::Array(listed) = expr_or_init(cx, peel_hir_expr_refs(receiver).0).kind =>
                        found(test, iter::chain([peel_hir_expr_refs(argument).0], listed).find_map(variant)),
                    ExprKind::MethodCall(_, _, [argument], _) if contains(test) => found(test, variant(peel_hir_expr_refs(argument).0)),
                    _ => ControlFlow::Continue(Descend::No),
                });
                if let Some((name, span)) = tested {
                    report(cx, expr.hir_id, span, format!("`if` over `{name}` sends each variant its condition leaves unnamed to one branch"));
                }
            }
            _ => {}
        }
    }

    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if local.els.is_some()
            && !expanded_externally(cx, local.span)
            && let Some((name, 2..)) = named(cx, local.pat)
        {
            report(cx, local.hir_id, local.pat.span, format!("`let .. else` sends each `{name}` variant its pattern leaves unnamed to `else`"));
        }
    }
}
