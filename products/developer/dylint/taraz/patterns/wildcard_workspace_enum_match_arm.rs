use core::cell::LazyCell;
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
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap, FxHashSet};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::pat_util::EnumerateAndAdjustIterator as _;
use rustc_hir::{Arm, BinOpKind, Expr, ExprKind, HirId, LetStmt, MatchSource, Pat, PatExpr, PatExprKind, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{AdtDef, Ty, TyCtxt, TypeckResults};
use rustc_span::{Span, Spanned, Symbol};

use crate::{Shared, constructed, emit, expanded_externally, is_error, paths, pattern_fields, result_parts, workspace_def};

// --- [MODELS] --------------------------------------------------------------------------

enum Pattern<'tcx> {
    Variant { adt: AdtDef<'tcx>, variant: DefId, required: bool },
    Scalar(Ty<'tcx>, Constant),
    CatchAll(Span),
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    contains: FxHashSet<DefId>,
}

lint!(Pass; WILDCARD_WORKSPACE_ENUM_MATCH_ARM: "`match` catch-all arms short of relaying an error unchanged, `if .. else` variant tests, \
    and `matches!` and `let .. else` patterns that send each workspace enum variant they leave unnamed to one branch");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self { contains: paths(tcx, PathNS::Value, &["slice::contains", "alloc::collections::VecDeque::contains", "std::collections::HashSet::contains", "alloc::collections::BTreeSet::contains"]) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn workspace_enum<'tcx>(cx: &LateContext<'tcx>, held: Ty<'tcx>) -> Option<AdtDef<'tcx>> { held.peel_refs().ty_adt_def().filter(|&adt| adt.is_enum() && owned_enum(cx, adt)) }

fn owned_enum(cx: &LateContext<'_>, adt: AdtDef<'_>) -> bool { !matches!(adt.opt_diag_name(cx), Some(sym::Option | sym::Result)) && workspace_def(cx, adt.did()) }

fn has_enum_constants(typeck: &TypeckResults<'_>, root: &Pat<'_>) -> bool {
    !root.walk_short(|pat| !(matches!(pat.res(typeck), Res::Def(DefKind::Const | DefKind::AssocConst, _)) && typeck.pat_ty(pat).peel_refs().is_enum()))
}

fn shape<'tcx>(cx: &LateContext<'tcx>, root: &'tcx Pat<'tcx>) -> impl Iterator<Item = (Vec<Either<DefId, usize>>, Pattern<'tcx>)> {
    let typeck = cx.typeck_results();
    let constants = LazyCell::new(|| ConstEvalCtxt::new(cx));
    let mut pending = vec![(Vec::new(), root, true)];
    iter::from_fn(move || {
        let (position, pat, required) = pending.pop()?;
        let held = pending.len();
        let stepped = |step: Either<DefId, usize>| iter::chain(position.iter().copied(), [step]).collect::<Vec<_>>();
        let shaped = match pat.kind {
            PatKind::Wild | PatKind::Binding(.., None) => Some((position, Pattern::CatchAll(pat.span))),
            PatKind::Binding(.., Some(inner)) | PatKind::Ref(inner, ..) => {
                pending.push((position, inner, required));
                None
            }
            PatKind::Deref(inner) => {
                pending.push((position, inner, false));
                None
            }
            PatKind::Or(alternatives) => {
                pending.extend(alternatives.iter().map(|alternative| (position.clone(), alternative, false)));
                None
            }
            PatKind::Tuple(fields, rest) => {
                pending.extend(fields.iter().enumerate_and_adjust(typeck.pat_ty(pat).tuple_fields().len(), rest).map(|(index, field)| (stepped(Either::Right(index)), field, required)));
                None
            }
            PatKind::Expr(expression @ PatExpr { kind: PatExprKind::Lit { .. }, .. })
                if required && let Some(value @ (Constant::Bool(_) | Constant::Char(_) | Constant::Int(_))) = constants.eval_pat_expr(expression) =>
                Some((position, Pattern::Scalar(typeck.pat_ty(pat), value))),
            PatKind::Expr(_) | PatKind::Struct(..) | PatKind::TupleStruct(..) => {
                pending.extend(pattern_fields(typeck, pat).map(|(field, inner)| (stepped(Either::Left(field)), inner, required)));
                typeck.pat_ty(pat).peel_refs().ty_adt_def().filter(|adt| adt.is_enum()).and_then(|adt| {
                    let selected = match pat.kind {
                        PatKind::Struct(path, ..) | PatKind::TupleStruct(path, ..) => typeck.qpath_res(&path, pat.hir_id),
                        _ => pat.res(typeck),
                    };
                    let variant = match selected {
                        Res::Def(DefKind::Variant, variant) => Some(variant),
                        _ => selected.ctor_parent(cx),
                    }?;
                    Some((position, Pattern::Variant { adt, variant, required }))
                })
            }
            PatKind::Missing | PatKind::Never | PatKind::Guard(..) | PatKind::Range(..) | PatKind::Slice(..) | PatKind::Err(_) => None,
        };
        pending[held..].reverse();
        Some(shaped)
    })
    .flatten()
}

fn named<'tcx>(cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) -> Option<(Symbol, usize)> {
    (!has_enum_constants(cx.typeck_results(), pat)).then_some(())?;
    shape(cx, pat)
        .filter_map(|(position, part)| match part {
            Pattern::Variant { adt, variant, .. } if owned_enum(cx, adt) && !adt.variant_list_has_applicable_non_exhaustive() => Some(((position, adt), variant)),
            Pattern::Variant { .. } | Pattern::Scalar(..) | Pattern::CatchAll(_) => None,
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
        let literal = |body: &Expr<'_>| {
            if let ExprKind::Lit(Spanned { node: LitKind::Bool(value), .. }) = peel_blocks(body).kind { Some(value) } else { None }
        };
        let relaying = |arm: &'tcx Arm<'tcx>, error: Option<Ty<'tcx>>| {
            let body = peel_blocks(arm.body);
            match arm.pat.kind {
                PatKind::Binding(_, binding, _, None) => {
                    let relayed = match body.kind {
                        ExprKind::Match(Expr { kind: ExprKind::Call(_, [held]), .. }, _, MatchSource::TryDesugar(_)) => held,
                        ExprKind::Call(wrapper, [held]) if matches!(wrapper.res(typeck), Res::Def(DefKind::Ctor(..), _)) && is_error(cx, typeck.expr_ty(body)) => held,
                        _ => body,
                    };
                    relayed.res_local_id() == Some(binding)
                }
                PatKind::TupleStruct(source, [Pat { kind: PatKind::Binding(_, binding, _, None), .. }], _)
                    if typeck.qpath_res(&source, arm.pat.hir_id).ctor_parent(cx).is_lang_item(cx, LangItem::ResultErr)
                        && error.is_some_and(|expected| result_parts(cx, typeck.expr_ty(body)).is_some_and(|(_, produced)| expected == produced)) =>
                    constructed(typeck, body)
                        .is_some_and(|(variant, mut fields)| variant.def_id.is_lang_item(cx, LangItem::ResultErr) && fields.next().is_some_and(|(_, value)| value.res_local_id() == Some(*binding))),
                _ => false,
            }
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
                let single = workspace_enum(cx, held)
                    .filter(|_| !arms.iter().all(catch_all))
                    .filter(|&adt| {
                        let mut pending = arms.iter().filter(|arm| arm.guard.is_none()).map(|arm| arm.pat).collect::<Vec<_>>();
                        let covered = iter::from_fn(|| {
                            pending.pop().map(|pat| match pat.kind {
                                PatKind::Or(alternatives) => {
                                    pending.extend(alternatives);
                                    None
                                }
                                _ => Some(pat),
                            })
                        })
                        .flatten()
                        .filter_map(|alternative| {
                            let pat = peel_hir_pat_refs(alternative).0;
                            let res = match pat.kind {
                                PatKind::TupleStruct(qpath, ..) | PatKind::Struct(qpath, ..) => typeck.qpath_res(&qpath, pat.hir_id),
                                _ => pat.res(typeck),
                            };
                            pattern_fields(typeck, pat).all(|(_, field)| !is_refutable(cx, field)).then(|| res.ctor_parent(cx).or_else(|| res.opt_def_id()))?
                        })
                        .collect::<FxHashSet<_>>();
                        adt.variants().iter().filter(|variant| !covered.contains(&variant.def_id)).count() == 1
                    })
                    .and_then(|_| arms.iter().rfind(|arm| catch_all(arm)))
                    .map(|arm| arm.hir_id);
                let shaped = arms.iter().filter(|arm| single != Some(arm.hir_id) && !(raised && relaying(arm, error))).map(|arm| (arm, shape(cx, arm.pat).collect_vec())).collect_vec();
                let (named, caught): (Vec<_>, Vec<_>) = shaped
                    .iter()
                    .enumerate()
                    .flat_map(|(index, (arm, parts))| {
                        let mixed = matches!(arm.pat.kind, PatKind::Or(alternatives @ [_, _, ..]) if alternatives.iter().any(is_wild));
                        parts.iter().filter_map(move |(position, part)| match *part {
                            Pattern::Variant { adt, .. } if owned_enum(cx, adt) => Some(Either::Left((index, position, adt))),
                            Pattern::CatchAll(span) if arm.guard.is_none() && !(mixed && position.is_empty()) => Some(Either::Right((index, position, span))),
                            Pattern::Variant { .. } | Pattern::CatchAll(_) | Pattern::Scalar(..) => None,
                        })
                    })
                    .partition_map(identity);
                let required = LazyCell::new(|| {
                    shaped
                        .iter()
                        .enumerate()
                        .flat_map(|(index, (_, parts))| {
                            parts
                                .iter()
                                .filter(|(_, part)| match part {
                                    Pattern::Variant { required, .. } => *required,
                                    Pattern::Scalar(..) => true,
                                    Pattern::CatchAll(_) => false,
                                })
                                .map(move |(position, part)| ((index, position.as_slice()), part))
                        })
                        .collect::<FxHashMap<_, _>>()
                });
                let covering = caught.into_iter().filter_map(|(index, position, span)| {
                    let mut enums = named.iter().filter(|&&(other, covered, _)| {
                        covered.starts_with(position)
                            && (index == other
                                || !shaped[index].1.iter().any(|(scope, part)| match (part, required.get(&(other, scope.as_slice()))) {
                                    (Pattern::Variant { adt, variant, required: true }, Some(Pattern::Variant { adt: owner, variant: selected, required: true })) =>
                                        owner == adt && selected != variant,
                                    (Pattern::Scalar(ty, value), Some(Pattern::Scalar(other_ty, other))) => ty == other_ty && value != other,
                                    (Pattern::Variant { .. } | Pattern::Scalar(..) | Pattern::CatchAll(_), Some(Pattern::Variant { .. } | Pattern::Scalar(..) | Pattern::CatchAll(_)) | None) => false,
                                }))
                    });
                    let adt = enums.try_fold(None, |first, &(_, _, adt)| (!adt.variant_list_has_applicable_non_exhaustive()).then_some(first.or(Some(adt))))??;
                    Some((adt, span))
                });
                covering.for_each(|(adt, span)| {
                    report(cx, expr.hir_id, span, format!("catch-all pattern covers each `{}` variant the other arms leave unnamed", cx.tcx.item_name(adt.did())));
                });
            }
            ExprKind::If(condition, then, Some(otherwise))
                if !expanded_externally(cx, expr.span)
                    && !matches!((condition.peel_drop_temps().kind, literal(then).zip(literal(otherwise))), (ExprKind::Let(_), Some((kept, other))) if kept != other) =>
            {
                let variant = |written: &'tcx Expr<'tcx>| {
                    workspace_enum(cx, typeck.expr_ty(written))
                        .filter(|adt| !adt.variant_list_has_applicable_non_exhaustive() && constructed(typeck, written).is_some())
                        .map(|adt| cx.tcx.item_name(adt.did()))
                };
                let tested = for_each_expr_without_closures(condition, |test| match test.kind {
                    ExprKind::DropTemps(_) | ExprKind::Unary(UnOp::Not, _) | ExprKind::Binary(Spanned { node: BinOpKind::And | BinOpKind::Or, .. }, ..) => ControlFlow::Continue(Descend::Yes),
                    kind => {
                        let found = match kind {
                            ExprKind::Binary(Spanned { node: BinOpKind::Eq | BinOpKind::Ne, .. }, left, right) => variant(right).or_else(|| variant(left)),
                            ExprKind::Let(bound) => named(cx, bound.pat).map(|(name, _)| name),
                            ExprKind::Match(_, [arm, ..], MatchSource::Normal)
                                if matching_root_macro_call(cx, test.span, sym::matches_macro).is_some()
                                    && let Some((name, 1)) = named(cx, arm.pat) =>
                                Some(name),
                            ExprKind::MethodCall(_, receiver, [argument], _) if fn_def_id(cx, test).is_some_and(|called| self.contains.contains(&called)) => variant(peel_hir_expr_refs(argument).0)
                                .or_else(|| match expr_or_init(cx, peel_hir_expr_refs(receiver).0).kind {
                                    ExprKind::Array(listed) => listed.iter().find_map(variant),
                                    _ => None,
                                }),
                            _ => None,
                        };
                        found.map_or(ControlFlow::Continue(Descend::No), |name| ControlFlow::Break((name, test.span.source_callsite())))
                    }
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
