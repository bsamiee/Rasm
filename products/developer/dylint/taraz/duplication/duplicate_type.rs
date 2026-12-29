use core::cell::LazyCell;
use core::cmp::Ordering;
use core::iter;
use std::collections::VecDeque;
use std::collections::hash_map::Entry;
use std::rc::Rc;

use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::{fn_def_id, is_lint_allowed, peel_blocks, peel_hir_expr_while, peel_hir_pat_refs, sym};
use itertools::Itertools as _;
use rustc_ast::tokenstream::TokenTree;
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap, FxHashSet, FxIndexMap, FxIndexSet};
use rustc_data_structures::smallvec::SmallVec;
use rustc_errors::{MultiSpan, listify};
use rustc_hir::def::{CtorKind, DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{Arm, Expr, ExprKind, MatchSource, PatExpr, PatExprKind, PatKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{AdtDef, Ty, TyCtxt};
use rustc_span::{ExpnKind, MacroKind, Span, Symbol};

use self::behavior::Behaviors;
use self::shape::{Case, Comparison, Shape, fields, nameable_visibility};
use crate::bodies::constructed;
use crate::definitions::{associated_trait, helper_arguments};
use crate::duplication::equivalence::Bodies;
use crate::origins::expanded_externally;
use crate::places::{accessed_field, pattern_fields};
use crate::report::emit;
use crate::types::signature;

// --- [MODULES] -------------------------------------------------------------------------

mod behavior;
mod shape;

// --- [TYPES] ---------------------------------------------------------------------------

struct MatchedArm<'tcx> {
    target: AdtDef<'tcx>,
    source: DefId,
    built: DefId,
    copied_payload: Option<bool>,
}

struct Conversion {
    pairs: Option<FxHashMap<DefId, DefId>>,
    retyped: bool,
    spans: Vec<Span>,
}

enum Duplicate<'spans> {
    Same(DefId, String),
    Generalized(DefId, String),
    Subset(DefId, String, String, &'spans [Span]),
    Kind(DefId, String, &'spans [Span]),
    Parallel(DefId, bool, &'spans [Span]),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn converted<'tcx>(cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> &'tcx Expr<'tcx> {
    let conversion = |item: Option<DefId>| matches!(item.and_then(|item| associated_trait(cx.tcx, item)).opt_diag_name(cx), Some(sym::Clone | sym::From | sym::Into | sym::ToOwned));
    peel_hir_expr_while(value, |inner| match inner.kind {
        ExprKind::MethodCall(_, receiver, [], _) if conversion(cx.typeck_results().type_dependent_def_id(inner.hir_id)) => Some(receiver),
        ExprKind::Call(_, [argument]) if conversion(fn_def_id(cx, inner)) => Some(argument),
        _ => None,
    })
}

fn path(tcx: TyCtxt<'_>, item: DefId) -> Option<String> {
    let mut walked = FxHashSet::default();
    let parents = tcx.visible_parent_map(());
    match item {
        local if local.is_local() => Some(tcx.item_name(local).to_string()),
        _ if iter::successors(parents.get(&item), |module| parents.get(module)).take_while(|&&module| walked.insert(module)).all(|&module| current(tcx, module)) => Some(tcx.def_path_str(item)),
        _ => external_path(tcx, item),
    }
}

fn external_path(tcx: TyCtxt<'_>, item: DefId) -> Option<String> {
    let root = item.krate.as_def_id();
    let mut pending = VecDeque::from([root]);
    let mut route = FxHashMap::default();
    let (module, item_name) = iter::from_fn(|| {
        let module = pending.pop_front()?;
        let mut children = tcx.module_children(module).iter().filter(|child| child.vis.is_public()).filter_map(|child| Some((child.res.opt_def_id()?, child.ident.name)));
        Some(children.find_map(|(def, name)| match tcx.def_kind(def) {
            _ if def == item => Some((module, name)),
            DefKind::Mod
                if def != root
                    && current(tcx, def)
                    && let Entry::Vacant(link) = route.entry(def) =>
            {
                link.insert((module, name));
                pending.push_back(def);
                None
            }
            _ => None,
        }))
    })
    .find_map(core::convert::identity)?;
    let mut names = iter::successors(route.get(&module), |(parent, _)| route.get(parent)).map(|&(_, name)| name).collect::<SmallVec<[Symbol; 8]>>();
    names.reverse();
    Some(iter::once(tcx.crate_name(root.krate)).chain(names).chain([item_name]).format("::").to_string())
}

fn current(tcx: TyCtxt<'_>, item: DefId) -> bool {
    tcx.lookup_deprecation(item).is_none() && tcx.lookup_stability(item).is_none_or(|stability| !stability.level.is_unstable() || tcx.features().enabled(stability.feature))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|_, shared| Pass<'tcx> {
    bodies: Rc<Bodies<'tcx>> = shared.bodies.clone(),
    conversions: FxIndexMap<DefId, FxIndexMap<DefId, Conversion>>,
}; DUPLICATE_TYPE: "local types and variants that repeat another type's fields or variants, and variants that repeat each other's fields");

impl<'tcx> LateLintPass<'tcx> for Pass<'tcx> {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn matched<'tcx>(cx: &LateContext<'tcx>, arm: &'tcx Arm<'tcx>, source: AdtDef<'tcx>) -> Option<MatchedArm<'tcx>> {
            let typeck = cx.typeck_results();
            let pattern = peel_hir_pat_refs(arm.pat).0;
            let (qpath, node) = match pattern.kind {
                PatKind::TupleStruct(qpath, ..) | PatKind::Struct(qpath, ..) => Some((qpath, pattern.hir_id)),
                PatKind::Expr(&PatExpr { kind: PatExprKind::Path(qpath), hir_id, .. }) => Some((qpath, hir_id)),
                _ => None,
            }?;
            let resolved = typeck.qpath_res(&qpath, node);
            matches!(resolved, Res::Def(DefKind::Variant | DefKind::Ctor(..), _)).then_some(())?;
            let variant = source.variant_of_res(resolved);
            let bound = pattern_fields(typeck, pattern)
                .filter_map(|(field, pattern)| match peel_hir_pat_refs(pattern).0.kind {
                    PatKind::Binding(_, binding, _, None) => Some((binding, field)),
                    _ => None,
                })
                .collect::<FxHashMap<_, _>>();
            let body = peel_blocks(arm.body);
            let (built, fields) = constructed(typeck, body)?;
            let target = typeck.expr_ty(body).ty_adt_def().filter(|adt| adt.is_enum())?;
            let reads = fields.map(|(field, value)| (field.did, (value, converted(cx, value)))).collect::<FxHashMap<_, _>>();
            (arm.guard.is_none() && reads.values().all(|&(_, read)| read.res_local_id().is_some_and(|binding| bound.contains_key(&binding)))).then(|| MatchedArm {
                target,
                source: variant.def_id,
                built: built.def_id,
                copied_payload: (built.fields.len() == variant.fields.len()
                    && reads.len() == built.fields.len()
                    && iter::zip(&built.fields, &variant.fields).all(|(target_field, source_field)| {
                        reads.get(&target_field.did).and_then(|&(_, read)| read.res_local_id()).and_then(|binding| bound.get(&binding)) == Some(&source_field.did)
                    }))
                .then(|| reads.values().any(|&(value, read)| typeck.expr_ty(value) != typeck.expr_ty(read))),
            })
        }

        let typeck = cx.typeck_results();
        let external = expanded_externally(cx, expr.span);
        let matching = match expr.kind {
            ExprKind::Match(scrutinee, arms, MatchSource::Normal | MatchSource::Postfix) if !external =>
                typeck.expr_ty_adjusted(scrutinee).peel_refs().ty_adt_def().filter(|adt| adt.is_enum() && arms.len() == adt.variants().len()).map(|source| (source, arms)),
            _ => None,
        }
        .and_then(|(source, arms)| Some((source, arms.iter().map(|arm| matched(cx, arm, source)).collect::<Option<Vec<_>>>()?)))
        .and_then(|(source, mapped)| match &mapped {
            [first, rest @ ..]
                if first.target.did() != source.did()
                    && first.target.variants().len() == mapped.len()
                    && rest.iter().all(|other| other.target == first.target)
                    && (first.target.all_fields().next().is_none() || mapped.iter().all(|arm| arm.copied_payload.is_some()))
                    && mapped.iter().map(|arm| arm.source).all_unique()
                    && mapped.iter().map(|arm| arm.built).all_unique() =>
                Some(((first.target.did(), source.did()), mapped.iter().map(|arm| (arm.built, arm.source)).collect(), mapped.iter().any(|arm| arm.copied_payload == Some(true)))),
            _ => None,
        });

        let copying = constructed(typeck, expr)
            .filter(|(variant, assigned)| !external && !variant.fields.is_empty() && assigned.len() == variant.fields.len())
            .and_then(|(_, assigned)| Some((typeck.expr_ty(expr).ty_adt_def().filter(|adt| adt.is_struct())?, assigned)))
            .and_then(|(built, assigned)| {
                let reads = assigned
                    .map(|(field, value)| {
                        let read = converted(cx, value);
                        let base = match read.kind {
                            ExprKind::Field(base, _) => Some(base),
                            _ => None,
                        }?;
                        Some((field.did, accessed_field(typeck, read)?, base.res_local_id()?, typeck.expr_ty_adjusted(base).peel_refs(), typeck.expr_ty(value) != typeck.expr_ty(read)))
                    })
                    .collect::<Option<Vec<_>>>()?;
                Some((built, reads))
            })
            .and_then(|(built, reads)| match &reads {
                [(_, _, binding, owner, _), rest @ ..]
                    if let Some(source) = owner.ty_adt_def()
                        && source.is_struct()
                        && source.did() != built.did()
                        && rest.iter().all(|&(_, _, other_binding, other_owner, _)| other_binding == *binding && other_owner == *owner) =>
                    Some(((built.did(), source.did()), reads.iter().map(|&(target, read, ..)| (target, read)).collect(), reads.iter().any(|&(.., retyped)| retyped))),
                _ => None,
            });

        [matching, copying].into_iter().flatten().for_each(|((target, source), pairs, retyped)| {
            let held = self.conversions.entry(target).or_default().entry(source).and_modify(|held| held.pairs = held.pairs.take().filter(|earlier| *earlier == pairs)).or_insert_with(|| Conversion {
                pairs: Some(pairs),
                retyped: false,
                spans: Vec::new(),
            });
            held.retyped |= retyped;
            held.spans.push(expr.span);
        });
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        fn payloads<'tcx>(cx: &LateContext<'tcx>, item: LocalDefId, shape: &Shape<'tcx>, index: &FxHashMap<(DefKind, Vec<Symbol>), Vec<&Shape<'tcx>>>) {
            let tcx = cx.tcx;
            let held = shape.cases.iter().filter(|case| case.variant.ctor_kind().is_none() && case.fields.len() > 1).filter_map(|case| {
                let records = index.get(&(DefKind::Struct, case.fields.iter().map(|(field, _)| field.name).collect()))?;
                let (record, held) = records
                    .iter()
                    .flat_map(|record| record.cases.iter().map(move |held| (record, held)))
                    .filter(|&(record, _)| nameable_visibility(tcx, record.item).partial_cmp(nameable_visibility(tcx, item.to_def_id()), tcx).is_some_and(Ordering::is_ge))
                    .filter(|&(record, _)| !tcx.adt_def(record.item).has_dtor(tcx))
                    .filter(|&(_, held)| case.variant.is_field_list_non_exhaustive() == held.variant.is_field_list_non_exhaustive())
                    .map(|(record, held)| (record, held, Comparison::new(tcx, (item, record.item), false)))
                    .find_map(|(record, held, mut unifier)| Some(record).zip(unifier.fields(&case.fields, &held.fields).then(|| unifier.well_formed()).flatten()))
                    .map(|(record, held)| (record, held.to_string()))?;
                let variant = case.variant;
                Some((variant.def_id.as_local()?, variant.name, path(tcx, record.item)?, held))
            });
            held.for_each(|(variant, variant_name, record_name, record_type)| {
                emit(cx, DUPLICATE_TYPE, tcx.local_def_id_to_hir_id(variant), tcx.def_span(variant), format!("variant `{variant_name}` repeats the fields of `{record_name}`"), |diag| {
                    _ = diag.help(format!("declare `{variant_name}({record_type})`"))
                });
            });
            let alike = |left: &Case<'tcx>, right: &Case<'tcx>| {
                left.variant.ctor_kind() == right.variant.ctor_kind()
                    && Comparison::new(tcx, (item, shape.item), false).fields(&left.fields, &right.fields)
                    && Comparison::new(tcx, (item, shape.item), false).fields(&right.fields, &left.fields)
            };
            let forwarding = |case: &Case<'tcx>| {
                case.variant
                    .def_id
                    .as_local()
                    .into_iter()
                    .flat_map(|variant| helper_arguments(tcx, variant.to_def_id(), Symbol::intern("error")))
                    .filter_map(|(_, tokens)| tokens.iter().exactly_one().ok())
                    .any(|token| matches!(token, TokenTree::Token(token, _) if token.is_ident_named(sym::transparent)))
            };
            let every = matches!(&shape.cases, [first, rest @ ..]
                if !rest.is_empty() && (first.variant.ctor_kind() != Some(CtorKind::Fn) && !first.fields.is_empty() || first.fields.len() > 1) && rest.iter().all(|case| alike(case, first)));
            let repeated: Option<_> = try {
                (!every).then_some(())?;
                tcx.get_diagnostic_item(sym::Error)
                    .is_some_and(|error| tcx.non_blanket_impls_for_ty(error, tcx.type_of(item).instantiate_identity().skip_normalization()).next().is_some())
                    .then_some(())?;
                let candidates = shape.cases.iter().filter(|case| !case.fields.is_empty() && !forwarding(case)).collect::<Vec<_>>();
                let group = candidates.iter().map(|case| candidates.iter().filter(|other| alike(other, case)).map(|other| other.variant).collect::<Vec<_>>()).find(|group| group.len() > 1)?;
                let listed = listify(&group, |variant| format!("`{}`", variant.name))?;
                let spans = group.iter().map(|variant| tcx.def_span(variant.def_id)).collect::<Vec<_>>();
                (listed, spans)
            };
            let name = tcx.item_name(item);
            every
                .then(|| {
                    (format!("every variant of `{name}` repeats the same fields"), None, format!("declare `{name}` as one struct of the shared fields holding what its variants differ by as a field"))
                })
                .or_else(|| {
                    repeated.map(|(listed, spans)| {
                        (
                            format!("error variants {listed} of `{name}` repeat the same fields"),
                            Some(spans),
                            format!("replace {listed} with one variant of the shared fields holding what they differ by as a field"),
                        )
                    })
                })
                .into_iter()
                .for_each(|(message, spans, help)| {
                    emit(cx, DUPLICATE_TYPE, tcx.local_def_id_to_hir_id(item), tcx.def_span(item), message, |diag| {
                        match spans {
                            Some(spans) => diag.span_note(spans, "repeated here"),
                            None => diag,
                        }
                        .help(help);
                    });
                });
        }

        fn report(cx: &LateContext<'_>, item: LocalDefId, duplicate: Duplicate<'_>, derive: Option<DefId>, mapping: Option<DefId>) {
            let tcx = cx.tcx;
            let name = tcx.item_name(item);
            let (message, note, help) = match duplicate {
                Duplicate::Same(other, path) => (
                    format!("`{name}` duplicates `{path}`"),
                    other.is_local().then(|| (MultiSpan::from_span(tcx.def_span(other)), format!("`{}` declared here", tcx.item_name(other)))),
                    format!("use `{path}` in place of `{name}`"),
                ),
                Duplicate::Generalized(other, varied) => {
                    let other = (other, tcx.item_name(other));
                    (
                        format!("`{name}` repeats `{}` with {varied}", other.1),
                        Some((MultiSpan::from_span(tcx.def_span(other.0)), format!("`{}` declared here", other.1))),
                        format!("use `{}` generic over the differing field types in place of `{name}`", other.1),
                    )
                }
                Duplicate::Subset(other, other_name, copied, spans) => (
                    format!("`{name}` repeats `{other_name}` fields {copied}"),
                    Some((MultiSpan::from_spans(spans.to_vec()), format!("built from `{other_name}` fields here"))),
                    match other.as_local() {
                        Some(_) => format!("hold `{name}` in `{other_name}` in place of {copied}"),
                        None => format!("use `{other_name}` in place of `{name}`"),
                    },
                ),
                Duplicate::Kind(other, other_name, spans) => (
                    format!("`{name}` repeats the variants of `{other_name}` without their fields"),
                    Some((MultiSpan::from_spans(spans.to_vec()), format!("built from a match on `{other_name}` here"))),
                    match derive.filter(|_| other.is_local()).and_then(|derive| path(tcx, derive)) {
                        Some(derive) => format!("derive `{name}` from `{other_name}` with `{derive}`"),
                        None => format!("match `{other_name}` in place of `{name}`"),
                    },
                ),
                Duplicate::Parallel(other, retyped, spans) => {
                    let other = tcx.item_name(other);
                    (
                        format!("`{name}` repeats `{other}` member by member"),
                        Some((MultiSpan::from_spans(spans.to_vec()), format!("converted from `{other}` here"))),
                        match (retyped, mapping.and_then(|mapping| path(tcx, mapping))) {
                            (false, _) => format!("use `{other}` in place of `{name}`"),
                            (true, Some(mapping)) => format!("derive the conversion of `{name}` from `{other}` with `{mapping}`"),
                            (true, None) => format!("use `{other}` generic over the differing member types in place of `{name}`"),
                        },
                    )
                }
            };
            emit(cx, DUPLICATE_TYPE, tcx.local_def_id_to_hir_id(item), tcx.def_span(item), message, |diag| {
                note.into_iter().for_each(|(span, text)| _ = diag.span_note(span, text));
                diag.help(help);
            });
        }

        fn reached(tcx: TyCtxt<'_>) -> FxIndexSet<DefId> {
            let items = tcx.hir_crate_items(());
            let declared = items.definitions().flat_map(|item| {
                let kind = tcx.def_kind(item);
                let signed = kind.is_fn_like().then(|| signature(tcx, item.to_def_id()).inputs_and_output);
                let fields = kind.is_adt().then(|| tcx.adt_def(item).all_fields().map(|field| tcx.type_of(field.did).instantiate_identity().skip_normalization()));
                signed.into_iter().flatten().chain(fields.into_iter().flatten())
            });
            let bodies =
                tcx.hir_body_owners().filter(|&owner| !tcx.is_typeck_child(owner.to_def_id())).flat_map(|owner| tcx.typeck(owner).node_types().items_in_stable_order().into_iter().map(|(_, &ty)| ty));
            declared.chain(bodies).flat_map(Ty::walk).filter_map(|argument| argument.as_type()?.ty_adt_def().map(AdtDef::did)).collect()
        }

        let tcx = cx.tcx;
        let items = tcx.hir_crate_items(());
        let locals = items.definitions().filter(|&item| matches!(tcx.def_kind(item), DefKind::Struct | DefKind::Enum)).collect::<Vec<_>>();
        let unchecked = |item: LocalDefId| expanded_externally(cx, tcx.def_span(item)) || is_lint_allowed(cx, DUPLICATE_TYPE, tcx.local_def_id_to_hir_id(item));
        let checked = locals.iter().copied().filter(|&item| !unchecked(item));
        let shapes = LazyCell::new(|| {
            locals
                .iter()
                .map(|item| item.to_def_id())
                .chain(
                    reached(tcx)
                        .into_iter()
                        .filter(|&item| !item.is_local() && tcx.visibility(item).is_public() && tcx.visible_parent_map(()).contains_key(&item) && !tcx.is_doc_hidden(item) && current(tcx, item)),
                )
                .filter_map(|item| Shape::read(tcx, item))
                .filter(|shape| shape.item.is_local() || path(tcx, shape.item).is_some())
                .collect::<Vec<_>>()
        });

        let key = |shape: &Shape<'_>| {
            (
                tcx.def_kind(shape.item),
                if shape.record() { shape.cases.iter().flat_map(|case| &case.fields).map(|(field, _)| field.name).collect() } else { shape.cases.iter().map(|case| case.variant.name).collect() },
            )
        };
        let index = LazyCell::new(|| shapes.iter().map(|shape| (key(shape), shape)).into_grouping_map_with_hasher(FxBuildHasher).collect::<Vec<_>>());
        let by_item = LazyCell::new(|| shapes.iter().map(|shape| (shape.item, shape)).collect::<FxHashMap<_, _>>());
        let position = locals.iter().enumerate().map(|(order, &item)| (item.to_def_id(), order)).collect::<FxHashMap<_, _>>();
        let behavior = Behaviors::new(cx, &self.bodies);
        let projects = |source: DefId, kind: &Shape<'tcx>| {
            by_item.get(&source).is_some_and(|full| !full.record() && !full.unit() && full.cases.iter().map(|case| case.variant.name).eq(kind.cases.iter().map(|case| case.variant.name)))
        };
        let earlier = |right: &Shape<'_>, left: &Shape<'_>| position.get(&right.item) < position.get(&left.item);

        let same_dependency = |item: LocalDefId, left: &Shape<'tcx>, candidates: &[&Shape<'tcx>]| {
            candidates.iter().filter(|right| !right.item.is_local()).find_map(|right| {
                Comparison::new(tcx, (item, right.item), false).shapes(left, right).filter(|&held| behavior.can_alias(item, held)).map(|held| Duplicate::Same(right.item, held.to_string()))
            })
        };
        let same_local = |item: LocalDefId, left: &Shape<'tcx>, candidates: &[&Shape<'tcx>]| {
            candidates.iter().filter_map(|right| Some((right, right.item.as_local()?))).filter(|&(_, other)| item != other).find_map(|(right, other)| {
                match Comparison::new(tcx, (item, right.item), false).shapes(left, right) {
                    Some(held) if !behavior.distinct(item, other) && (Comparison::new(tcx, (other, left.item), false).shapes(right, left).is_none() || earlier(right, left)) =>
                        Some(Duplicate::Same(right.item, held.to_string())),
                    Some(_) | None => None,
                }
            })
        };
        let generalized = |item: LocalDefId, left: &Shape<'tcx>, candidates: &[&Shape<'tcx>]| {
            candidates
                .iter()
                .filter(|right| right.item.is_local() && earlier(right, left))
                .map(|right| (right, Comparison::new(tcx, (item, right.item), true)))
                .filter_map(|(right, mut unifier)| unifier.shapes(left, right).map(|_| (right, unifier)))
                .filter(|(right, unifier)| unifier.shared() && right.item.as_local().is_some_and(|other| !behavior.distinct(item, other)))
                .filter_map(|(right, unifier)| Some((right, unifier.into_differences()?)))
                .map(|(right, differences)| (right, differences.into_iter().collect::<Vec<_>>()))
                .find_map(|(right, differences)| Some(Duplicate::Generalized(right.item, listify(&differences, |(from, to)| format!("`{from}` in place of `{to}`"))?)))
        };

        let mappings = |target| self.conversions.get(&target).into_iter().flatten().filter_map(|(&source, conversion)| Some((source, conversion, conversion.pairs.as_ref()?)));
        let subset = |item: LocalDefId, left: &Shape<'tcx>| {
            let copied = left.cases.iter().flat_map(|case| &case.fields).collect::<Vec<_>>();
            mappings(left.item)
                .filter(|(_, conversion, _)| left.record() && !conversion.retyped)
                .filter_map(|(source, conversion, pairs)| Some((source, conversion, pairs, fields(tcx, source, tcx.adt_def(source).non_enum_variant())?)))
                .filter(|(.., held)| copied.len() < held.len())
                .map(|(source, conversion, pairs, held)| (source, conversion, pairs, held.into_iter().map(|paired @ (field, _)| (field.did, paired)).collect::<FxHashMap<_, _>>()))
                .filter_map(|(source, conversion, pairs, held)| {
                    Some((source, conversion, copied.iter().map(|&&field| Some((field, *held.get(pairs.get(&field.0.did)?)?))).collect::<Option<Vec<_>>>()?))
                })
                .filter_map(|(source, conversion, paired)| {
                    let mut unifier = Comparison::new(tcx, (item, source), false);
                    paired.iter().all(|&(field, other)| unifier.fields(&[field], &[other])).then_some((source, conversion))
                })
                .find_map(|(source, conversion)| Some(Duplicate::Subset(source, path(tcx, source)?, listify(&copied, |&&(field, _)| format!("`{}`", field.name))?, &conversion.spans)))
        };
        let kind = |left: &Shape<'tcx>| {
            mappings(left.item)
                .filter(|&(source, ..)| left.unit() && projects(source, left))
                .filter(|(_, _, pairs)| pairs.iter().all(|(&target_variant, &source_variant)| tcx.item_name(target_variant) == tcx.item_name(source_variant)))
                .find_map(|(source, conversion, _)| Some(Duplicate::Kind(source, path(tcx, source)?, &conversion.spans)))
        };
        let duplicate = |item: LocalDefId, left: &Shape<'tcx>| {
            let candidates = index.get(&key(left)).map_or_default(Vec::as_slice);
            same_dependency(item, left, candidates).or_else(|| same_local(item, left, candidates)).or_else(|| generalized(item, left, candidates)).or_else(|| subset(item, left)).or_else(|| kind(left))
        };
        let members = |owner: DefId| match tcx.adt_def(owner) {
            adt if adt.is_enum() => adt.variants().iter().map(|variant| variant.def_id).collect::<FxHashSet<_>>(),
            adt => adt.all_fields().map(|field| field.did).collect(),
        };
        let parallel = |item: LocalDefId| {
            let target = item.to_def_id();
            mappings(target)
                .filter(|&(source, ..)| source.as_local().is_some_and(|local| !behavior.distinct(item, local)))
                .filter(|&(source, _, pairs)| {
                    let (built, read) = (members(target), pairs.values().copied().collect::<FxHashSet<_>>());
                    pairs.len() == built.len() && pairs.keys().all(|field| built.contains(field)) && read == members(source) && read.len() == pairs.len()
                })
                .find_map(|(source, conversion, pairs)| {
                    (conversion.retyped || Comparison::new(tcx, (item, source), false).converted(pairs)).then(|| Duplicate::Parallel(source, conversion.retyped, &conversion.spans))
                })
        };

        let projecting = |item: DefId| by_item.get(&item).is_some_and(|generated| generated.unit() && locals.iter().any(|other| projects(other.to_def_id(), generated)));
        let conversion = |item: DefId| {
            matches!(tcx.def_kind(item), DefKind::Impl { of_trait: true })
                && tcx.is_diagnostic_item(sym::From, tcx.impl_trait_id(item))
                && tcx.impl_trait_ref(item).instantiate_identity().skip_normalization().args.types().all(|converted| converted.ty_adt_def().is_some_and(|adt| adt.is_struct() && adt.did().is_local()))
        };
        let expander = |produced: &dyn Fn(DefId) -> bool| {
            items.definitions().filter(|&item| expanded_externally(cx, tcx.def_span(item))).find_map(|item| {
                let expansion = tcx.def_span(item).ctxt().outer_expn_data();
                (matches!(expansion.kind, ExpnKind::Macro(MacroKind::Derive, _)) && produced(item.to_def_id())).then_some(expansion.macro_def_id?)
            })
        };
        let derives = LazyCell::new(|| (expander(&projecting), expander(&conversion)));

        checked
            .scan(FxHashSet::default(), |same, item| {
                let left = by_item.get(&item.to_def_id()).copied().filter(|left| left.record() || tcx.adt_def(item).is_enum());
                let found = left
                    .and_then(|left| duplicate(item, left))
                    .or_else(|| parallel(item))
                    .filter(|duplicate| !matches!(duplicate, Duplicate::Generalized(other, _) if same.contains(&(*other, item.to_def_id()))));
                found
                    .as_ref()
                    .and_then(|candidate| match candidate {
                        Duplicate::Same(other, _) => Some(*other),
                        Duplicate::Generalized(..) | Duplicate::Subset(..) | Duplicate::Kind(..) | Duplicate::Parallel(..) => None,
                    })
                    .into_iter()
                    .for_each(|other| _ = same.insert((item.to_def_id(), other)));
                Some((item, left, found))
            })
            .for_each(|(item, left, found)| {
                found.into_iter().for_each(|reported| report(cx, item, reported, derives.0, derives.1));
                left.filter(|left| !left.record()).into_iter().for_each(|left| payloads(cx, item, left, &index));
            });
    }
}
