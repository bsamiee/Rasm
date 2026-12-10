use core::ops::ControlFlow;
use core::{iter, mem};
use std::rc::Rc;

use clippy_utils::diagnostics::span_lint_hir_and_then;
use clippy_utils::res::MaybeQPath as _;
use clippy_utils::source::snippet;
use clippy_utils::visitors::{for_each_expr, is_const_evaluatable};
use clippy_utils::{SpanlessHash, peel_blocks, peel_hir_expr_refs};
use itertools::Itertools as _;
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::{FxHashMap, FxHashSet, FxIndexMap, FxIndexSet};
use rustc_errors::listify;
use rustc_hir::def::DefKind;
use rustc_hir::def_id::LocalDefId;
use rustc_hir::{Block, Closure, ClosureKind, CoroutineKind, CoroutineSource, Expr, ExprKind, Node};
use rustc_lint::{LateContext, LateLintPass, Lint};
use rustc_middle::ty::adjustment::{Adjust, DerefAdjustKind, PointerCoercion};
use rustc_middle::ty::print::{PrintTraitRefExt as _, with_forced_trimmed_paths};
use rustc_middle::ty::{self, EarlyBinder, GenericArg, GenericArgs, TraitRef, Ty, TyCtxt, TypeFoldable, TypeVisitableExt as _, TypeckResults, Unnormalized};
use rustc_span::Symbol;
use rustc_trait_selection::regions::test_region_obligations;
use rustc_trait_selection::traits::{Obligation, ObligationCause, ObligationCtxt};
use rustc_type_ir::Upcast as _;

use super::{Bodies, owner, substitute_types};
use crate::{constructed, derived_impl, expanded_externally, impl_owner, is_error, item_path, literal_or_const, parameter};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass<'tcx> {
    bodies: Rc<Bodies<'tcx>>,
}

impl<'tcx> Pass<'tcx> {
    pub(crate) const fn new(_: TyCtxt<'tcx>, bodies: Rc<Bodies<'tcx>>) -> Self { Self { bodies } }
}

lint!(Pass<'_>;
    DUPLICATE_BODY: "functions and methods that repeat the body and signature of another function",
    PARAMETERIZABLE_BODY: "functions that repeat another function's body with other literals or constants, or with one other type"
);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn value(tcx: TyCtxt<'_>, function: LocalDefId) -> &Expr<'_> {
    let value = peel_blocks(tcx.hir_body_owned_by(function).value);
    match value.kind {
        ExprKind::Closure(&Closure { kind: ClosureKind::Coroutine(CoroutineKind::Desugared(_, CoroutineSource::Fn)), body, .. })
            if let ExprKind::Block(Block { expr: Some(tail), .. }, _) = tcx.hir_body(body).value.kind =>
            peel_blocks(tail.peel_drop_temps()),
        _ => value,
    }
}

fn substantive(tcx: TyCtxt<'_>, function: LocalDefId) -> bool {
    let mut operated = false;
    for_each_expr(tcx, value(tcx, function), |expr| match expr.kind {
        ExprKind::Lit(_) | ExprKind::Path(_) | ExprKind::Block(..) | ExprKind::DropTemps(_) | ExprKind::AddrOf(..) | ExprKind::Closure(_) => ControlFlow::Continue(()),
        _ if mem::replace(&mut operated, true) => ControlFlow::Break(()),
        _ => ControlFlow::Continue(()),
    })
    .is_some()
}

fn bound_to_trait<'tcx>(tcx: TyCtxt<'tcx>, function: LocalDefId) -> bool {
    fn rebased<'tcx, T>(tcx: TyCtxt<'tcx>, value: T, arguments: GenericArgs<'tcx>, owner: Ty<'tcx>) -> T
    where T: TypeFoldable<TyCtxt<'tcx>> {
        substitute_types(tcx, EarlyBinder::bind(tcx, value).instantiate(tcx, arguments).skip_normalization(), |held| (held == owner).then_some(tcx.types.self_param))
    }

    let module = |item: LocalDefId| tcx.parent_module_from_def_id(item);
    let Some(declaration) = tcx.trait_item_of(function).filter(|declaration| declaration.as_local().is_none_or(|declaration| module(declaration) == module(function))) else { return false };
    let implementation = tcx.parent(function.to_def_id());
    let implemented = tcx.parent(declaration);
    let header = tcx.impl_trait_ref(implementation).instantiate_identity().skip_normalization();
    let declared = GenericArgs::identity_for_item(tcx, declaration);
    let inherited = GenericArgs::identity_for_item(tcx, implementation)
        .iter()
        .map(|argument| iter::zip(header.args, declared).find_map(|(held, target)| (held == argument).then_some(target)))
        .collect::<Option<Vec<_>>>();
    let Some(inherited) = inherited else { return false };
    let arguments = declared.rebase_onto(tcx, implemented, tcx.mk_args(&inherited));
    let original_owner = header.self_ty();
    let owner = tcx.type_of(implementation).instantiate(tcx, arguments).skip_normalization();
    let [body_owner, declared_owner] = [original_owner, owner].map(|held| tcx.erase_and_anonymize_regions(held));
    let typeck = tcx.typeck(function);
    let param_env = tcx.param_env(declaration);
    let sized = tcx.require_lang_item(LangItem::Sized, tcx.def_span(function));
    let known = tcx.liberate_late_bound_regions(declaration, tcx.fn_sig(declaration).instantiate_identity().skip_normalization()).inputs_and_output.iter().collect();
    rebased(tcx, header, arguments, owner) == TraitRef::identity(tcx, implemented)
        && test_region_obligations(tcx, function, param_env, &known, |infcx| {
            let obligations = ObligationCtxt::new(infcx);
            let required = |clause: ty::Clause<'tcx>| Obligation::new(tcx, ObligationCause::dummy(), param_env, clause);
            obligations
                .register_obligations(tcx.clauses_of(function).instantiate_identity(tcx).clauses.into_iter().map(|clause| required(rebased(tcx, clause.skip_normalization(), arguments, owner))));
            let available = for_each_expr(tcx, tcx.hir_body_owned_by(function).value, |expr| {
                let adjustments = typeck.expr_adjustments(expr);
                let types = iter::once(typeck.expr_ty(expr)).chain(adjustments.iter().map(|adjustment| adjustment.target));
                let coerced = iter::zip(types.clone(), adjustments).any(|(source, adjustment)| {
                    matches!(adjustment.kind, Adjust::Pointer(PointerCoercion::Unsize) | Adjust::Deref(DerefAdjustKind::Overloaded(_) | DerefAdjustKind::Pin) | Adjust::GenericReborrow(_))
                        && (source.contains(body_owner) || adjustment.target.contains(body_owner))
                });
                let affected = types.filter(|held| held.contains(body_owner)).map(|held| (held, rebased(tcx, held.peel_refs(), arguments, declared_owner))).collect::<Vec<_>>();
                let resolved = typeck.type_dependent_def_id(expr.hir_id).or_else(|| expr.res(typeck).opt_def_id());
                let called = resolved
                    .filter(|&called| matches!(tcx.def_kind(called), DefKind::Fn | DefKind::AssocFn | DefKind::Const | DefKind::AssocConst | DefKind::Static { .. }))
                    .map(|called| (called, typeck.node_args(expr.hir_id)))
                    .filter(|(_, called_args)| called_args.types().any(|held| held.contains(body_owner)))
                    .map(|(called, called_args)| (called, rebased(tcx, called_args, arguments, declared_owner)));
                if matches!(expr.kind, ExprKind::Field(base, _) if typeck.expr_ty_adjusted(base).peel_refs() == body_owner)
                    || resolved.and_then(|item| impl_owner(tcx, item)) == Some(original_owner)
                    || typeck.expr_ty_adjusted(expr).peel_refs() == body_owner && constructed(typeck, expr).is_some()
                    || coerced
                    || affected.iter().any(|(_, held)| held.has_erased_regions())
                    || called.is_some_and(|(_, called_args)| called_args.has_erased_regions())
                {
                    ControlFlow::Break(())
                } else {
                    let formed = affected
                        .into_iter()
                        .flat_map(|(source, held)| iter::once(ty::ClauseKind::WellFormed(held.into()).upcast(tcx)).chain((!source.is_ref()).then(|| TraitRef::new(tcx, sized, [held]).upcast(tcx))));
                    let bounds = called.into_iter().flat_map(|(called, called_args)| tcx.clauses_of(called).instantiate(tcx, called_args).clauses).map(Unnormalized::skip_normalization);
                    obligations.register_obligations(formed.chain(bounds).map(required));
                    ControlFlow::Continue(())
                }
            })
            .is_none();
            (available && obligations.evaluate_obligations_error_on_ambiguity().no_errors()).ok_or(())
        })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass<'tcx> {
    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        fn clustered<T>(tcx: TyCtxt<'_>, mut pending: Vec<LocalDefId>, mut varied: impl FnMut(LocalDefId, LocalDefId) -> Option<T>) -> impl Iterator<Item = (Vec<LocalDefId>, Option<T>)>
        where T: Clone + PartialEq {
            let expansion = move |function: LocalDefId| tcx.def_span(function).macro_backtrace().last().and_then(|expansion| expansion.macro_def_id);
            iter::from_fn(move || {
                let &root = pending.first()?;
                let written = expansion(root);
                let mut shared = None;
                let mut joins = |found: T| *shared.get_or_insert_with(|| found.clone()) == found;
                let functions =
                    pending.extract_if(.., |&mut function| function == root || (written.is_none() || expansion(function) != written) && varied(root, function).is_some_and(&mut joins)).collect();
                Some((functions, shared))
            })
        }

        fn report(cx: &LateContext<'_>, lint: &'static Lint, function: LocalDefId, message: String, repeats: &[LocalDefId], help: String) {
            span_lint_hir_and_then(cx, lint, cx.tcx.local_def_id_to_hir_id(function), cx.tcx.def_span(function), message, |diag| {
                diag.span_note(repeats.iter().map(|&repeat| cx.tcx.def_span(repeat)).collect::<Vec<_>>(), "repeated here");
                diag.help(help);
            });
        }

        fn varied_type<'tcx>(bodies: &Bodies<'tcx>, cx: &LateContext<'tcx>, earlier: LocalDefId, later: LocalDefId) -> Option<(Ty<'tcx>, FxIndexSet<TraitRef<'tcx>>)> {
            let tcx = cx.tcx;
            let (earlier_contract, later_contract) =
                (owner(tcx, earlier) == owner(tcx, later) && substantive(tcx, earlier)).then(|| bodies.callable(tcx, earlier).zip(bodies.callable(tcx, later)))??;
            let [from_types, to_types] = [&earlier_contract, &later_contract]
                .map(|contract| contract.signature.skip_binder().inputs_and_output.iter().flat_map(Ty::walk).filter_map(GenericArg::as_type).filter(|held| held.is_adt()).collect::<FxIndexSet<_>>());
            let swapped = |from: Ty<'tcx>, to: Ty<'tcx>| move |held: Ty<'tcx>| (held == to).then_some(from);
            let (from, to) = (&from_types - &to_types).into_iter().sorted_by_key(|held| held.walk().count()).cartesian_product(&to_types - &from_types).find(|&(from, to)| {
                from.ty_adt_def() != to.ty_adt_def()
                    && substitute_types(tcx, (later_contract.signature, later_contract.clauses), swapped(from, to)) == (earlier_contract.signature, earlier_contract.clauses)
            })?;
            let ctor_of = |held: Ty<'tcx>, adt: Ty<'tcx>| matches!(*held.kind(), ty::FnDef(ctor, _) if adt.ty_adt_def().is_some_and(|built| built.did() == tcx.parent(ctor)));
            bodies.equal(
                cx,
                earlier,
                later,
                |left_typeck, left_expr, right_typeck, right_expr| {
                    let [left_ty, right_ty] = [left_typeck.expr_ty(left_expr), right_typeck.expr_ty(right_expr)].map(|held| tcx.erase_and_anonymize_regions(held));
                    [(left_expr, left_ty), (right_expr, right_ty)].into_iter().all(|(expr, held)| matches!((expr.kind, held.kind()), (ExprKind::Path(_), ty::FnDef(..) | ty::Adt(..))))
                        && (substitute_types(tcx, right_ty, swapped(from, to)) == left_ty || ctor_of(left_ty, from) && ctor_of(right_ty, to))
                },
                |left, right| substitute_types(tcx, right, swapped(from, to)) == left,
            )?;
            let typeck = tcx.typeck(earlier);
            let mut traits = FxIndexSet::default();
            let foreign = for_each_expr(tcx, tcx.hir_body_owned_by(earlier).value, |expr| {
                let called = typeck.type_dependent_def_id(expr.hir_id).or_else(|| expr.res(typeck).opt_def_id().filter(|&item| tcx.def_kind(item) == DefKind::AssocFn));
                let arguments = typeck.node_args(expr.hir_id);
                traits.extend(
                    called
                        .filter(|_| arguments.types().next().map(Ty::peel_refs) == Some(from))
                        .and_then(|item| tcx.trait_of_assoc(item))
                        .map(|implemented| TraitRef::from_assoc(tcx, implemented, arguments))
                        .map(|bound| substitute_types(tcx, bound, |written| (written == from).then(|| Ty::new_param(tcx, 0, Symbol::intern("S"))))),
                );
                match called.and_then(|item| impl_owner(tcx, item)).and_then(Ty::ty_adt_def) {
                    Some(inherent) if [from, to].into_iter().any(|held| held.ty_adt_def() == Some(inherent)) => ControlFlow::Break(()),
                    _ => ControlFlow::Continue(()),
                }
            })
            .is_some();
            (!foreign && !traits.is_empty()).then_some((from, traits))
        }

        fn duplicated(cx: &LateContext<'_>, group: &[LocalDefId]) {
            let tcx = cx.tcx;
            let [first, rest @ ..] = group else { return };
            let deletable = |function: LocalDefId| !matches!(tcx.assoc_parent(function.to_def_id()), Some((_, DefKind::Trait | DefKind::Impl { of_trait: true })));
            let pairs = group.iter().enumerate().filter(|&(_, &function)| deletable(function)).filter_map(|(index, &duplicate)| {
                let (_, &kept) = group.iter().enumerate().find(|&(at, &kept)| (at < index || !deletable(kept)) && owner(tcx, kept) == owner(tcx, duplicate))?;
                Some((duplicate, kept))
            });
            for (duplicate, kept) in pairs {
                let [duplicate_path, kept_path] = [duplicate, kept].map(|function| item_path(cx, function.to_def_id()));
                span_lint_hir_and_then(
                    cx,
                    DUPLICATE_BODY,
                    tcx.local_def_id_to_hir_id(duplicate),
                    tcx.def_span(duplicate),
                    format!("`{duplicate_path}` repeats the body and signature of `{kept_path}`"),
                    |diag| _ = diag.span_note(tcx.def_span(kept), format!("`{kept_path}` declared here")).help(format!("delete `{duplicate_path}` and call `{kept_path}` at each call site")),
                );
            }
            let forwarded = group.iter().all(|&function| match peel_hir_expr_refs(value(tcx, function)).0.kind {
                ExprKind::Field(base, _) => parameter(tcx.hir_body_owned_by(function), base) == Some(0),
                ExprKind::Call(callee, _) =>
                    callee.res(tcx.typeck(function)).opt_def_id().is_some_and(|called| tcx.inherent_impl_of_assoc(called).is_some() && impl_owner(tcx, called) == owner(tcx, function)),
                _ => false,
            });
            let Some(declaration) = tcx.trait_item_of(*first).filter(|&declaration| !forwarded && rest.iter().all(|&function| tcx.trait_item_of(function) == Some(declaration))) else { return };
            let implemented = tcx.parent(declaration);
            let [method, name] = [declaration, implemented].map(|item| tcx.item_name(item));
            let defaultable = declaration.as_local().filter(|_| !tcx.defaultness(declaration).has_value() && group.iter().all(|&function| bound_to_trait(tcx, function)));
            let adt = |function: LocalDefId| owner(tcx, function).and_then(Ty::ty_adt_def);
            let generic = adt(*first).filter(|common| !common.is_fundamental() && rest.iter().all(|&function| adt(function) == Some(*common)));
            let shared = |help: String| {
                let owners = listify(&group.iter().filter_map(|&function| owner(tcx, function)).collect::<Vec<_>>(), |held| with_forced_trimmed_paths!(format!("`{held}`")))?;
                Some((*first, format!("`{name}` impls for {owners} have the same `{method}` body"), rest, help))
            };
            let finding = match (defaultable, generic) {
                (Some(local), _) if tcx.local_trait_impls(implemented).len() == group.len() => Some((
                    local,
                    format!("every `{name}` impl has the same `{method}` body"),
                    group,
                    format!("move the body into `{name}::{method}` as its default and delete `{method}` from each impl"),
                )),
                (Some(_), _) => shared(format!("move the body into `{name}::{method}` as its default and delete each repeated `{method}`")),
                (None, _) if implemented.is_local() => None,
                (None, Some(common)) => shared(format!("replace the impls with one `{name}` impl generic over `{}` type arguments", tcx.def_path_str(common.did()))),
                (None, None) => shared(format!("replace the implementing types with one type holding what they differ by as a field and one `{name}` impl")),
            };
            if let Some((function, message, repeats, help)) = finding {
                report(cx, DUPLICATE_BODY, function, message, repeats, help);
            }
        }

        let tcx = cx.tcx;
        let bodies = &self.bodies;
        let functions = tcx
            .hir_body_owners()
            .filter(|&owner| {
                matches!(tcx.def_kind(owner), DefKind::Fn | DefKind::AssocFn)
                    && !expanded_externally(cx, tcx.def_span(owner))
                    && !tcx.impl_of_assoc(owner.to_def_id()).is_some_and(|implementation| derived_impl(tcx, implementation))
            })
            .filter_map(|function| Some((function, bodies.callable(tcx, function)?)))
            .collect::<Vec<_>>();
        let mut by_signature = FxIndexMap::<_, Vec<LocalDefId>>::default();
        for (function, contract) in &functions {
            by_signature.entry(contract).or_default().push(*function);
        }
        let literal_difference = |left_typeck: &TypeckResults<'tcx>, left_expr: &Expr<'_>, right_typeck: &TypeckResults<'tcx>, right_expr: &Expr<'_>| {
            literal_or_const(left_typeck, left_expr)
                && literal_or_const(right_typeck, right_expr)
                && tcx.erase_and_anonymize_regions(left_typeck.expr_ty(left_expr)) == tcx.erase_and_anonymize_regions(right_typeck.expr_ty(right_expr))
        };
        let mut compared = FxHashMap::default();
        let groups = by_signature
            .into_values()
            .map(|bucket| {
                clustered(tcx, bucket, |kept, function| {
                    let differences = bodies.equal(cx, kept, function, literal_difference, |first, second| first == second)?;
                    compared.entry((kept, function)).insert_entry(differences).get().is_empty().then_some(())
                })
                .collect::<Vec<_>>()
            })
            .collect::<Vec<_>>();
        for (group, _) in groups.iter().flatten().filter(|(group, _)| matches!(group, [first, _, ..] if !is_const_evaluatable(tcx, tcx.typeck(*first), value(tcx, *first)))) {
            duplicated(cx, group);
        }
        let distinct = groups.iter().flatten().filter_map(|(group, _)| group.first()).collect::<FxHashSet<_>>();
        let mut by_shape = FxIndexMap::<_, Vec<LocalDefId>>::default();
        for (function, contract) in functions.iter().filter(|(function, _)| distinct.contains(function)) {
            let mut hasher = SpanlessHash::new(cx);
            hasher.hash_body(tcx.hir_body_owned_by(*function).id());
            by_shape.entry((hasher.finish(), contract.attributes)).or_default().push(*function);
        }
        let names = |listed: &[LocalDefId]| listify(listed, |&function| format!("`{}`", item_path(cx, function.to_def_id())));
        let valued = groups
            .iter()
            .flat_map(|bucket| {
                clustered(tcx, bucket.iter().filter_map(|(group, _)| group.first()).copied().collect(), |earlier, later| {
                    let differences = compared.get(&(earlier, later))?;
                    let [earlier_owner, later_owner] = [earlier, later].map(|function| owner(tcx, function));
                    let fieldless = |held: Ty<'tcx>| held.ty_adt_def().is_some_and(|adt| adt.is_struct() && adt.all_fields().next().is_none()) && !is_error(cx, held);
                    match (tcx.trait_item_of(earlier), tcx.trait_item_of(later)) {
                        _ if is_const_evaluatable(tcx, tcx.typeck(earlier), value(tcx, earlier))
                            || differences.iter().all(|&(site, _)| matches!(tcx.parent_hir_node(site), Node::Arm(arm) if arm.body.hir_id == site)) =>
                            None,
                        (None, _) | (_, None) => (earlier_owner == later_owner
                            && substantive(tcx, earlier)
                            && !differences
                                .iter()
                                .all(|&(site, _)| matches!(tcx.parent_hir_node(site), Node::Expr(Expr { kind: ExprKind::Binary(operator, ..), .. }) if operator.node.is_comparison())))
                        .then_some(None),
                        (Some(declaration), Some(other)) =>
                            (other == declaration && [earlier_owner, later_owner].into_iter().flatten().all(fieldless) && [earlier, later].into_iter().all(|function| bound_to_trait(tcx, function)))
                                .then(|| Some(tcx.parent(declaration))),
                    }
                })
            })
            .filter_map(|(family, shared)| {
                let implemented = shared?;
                let every = names(&family)?;
                let (&root, members) = family.split_first()?;
                let sites = members.iter().filter_map(|member| compared.get(&(root, *member))).flatten().map(|&(site, _)| site).collect::<FxIndexSet<_>>();
                let written = sites.iter().map(|&site| snippet(cx, tcx.hir_span(site), "..")).unique().collect::<Vec<_>>();
                let other = match &written {
                    [_] => "another value",
                    _ => "other values",
                };
                let varied = format!("{other} in place of {}", listify(&written, |value| format!("`{value}`"))?);
                let typeck = tcx.typeck(root);
                let body = peel_blocks(tcx.hir_body_owned_by(root).value);
                let passed = |arguments: &[Expr<'_>]| sites.iter().all(|&site| arguments.iter().any(|argument| argument.hir_id == site));
                let direct = match body.kind {
                    ExprKind::Call(callee, arguments) if passed(arguments) => callee.res(typeck).opt_def_id(),
                    ExprKind::MethodCall(_, _, arguments, _) if passed(arguments) => typeck.type_dependent_def_id(body.hir_id),
                    _ => None,
                }
                .filter(|&called| matches!(tcx.def_kind(called), DefKind::Fn | DefKind::AssocFn));
                let help = with_forced_trimmed_paths!(match (implemented, direct) {
                    (Some(implemented), _) => format!(
                        "replace {} with one type holding the value as a field and one `{}` impl",
                        listify(&family.iter().filter_map(|&function| owner(tcx, function)).collect::<Vec<_>>(), |held| format!("`{held}`"))?,
                        tcx.item_name(implemented)
                    ),
                    (None, Some(called)) => format!("call `{}` directly at each call site of {every}", item_path(cx, called)),
                    (None, None) => format!(
                        "replace {every} with one function that takes {}",
                        match sites.len() {
                            1 => "the value as a parameter",
                            _ => "the values as parameters",
                        }
                    ),
                });
                Some((family, varied, help))
            });
        let typed = by_shape.into_values().flat_map(|bucket| clustered(tcx, bucket, |earlier, later| varied_type(bodies, cx, earlier, later))).filter_map(|(family, shared)| {
            let (from, traits) = shared?;
            let every = names(&family)?;
            Some(with_forced_trimmed_paths!((
                family,
                format!("another type in place of `{from}`"),
                format!("replace {every} with one function generic over `S: {}`", traits.iter().map(|bound| bound.print_only_trait_path()).format(" + "))
            )))
        });
        for (family, varied, help) in valued.chain(typed) {
            if let [root, members @ ..] = &family
                && let Some(listed) = names(members)
            {
                let repeat = match members {
                    [_] => "repeats",
                    _ => "repeat",
                };
                report(cx, PARAMETERIZABLE_BODY, *root, format!("{listed} {repeat} the body of `{}` with {varied}", item_path(cx, root.to_def_id())), members, help);
            }
        }
    }
}
