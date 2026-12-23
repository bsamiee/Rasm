use core::iter;

use clippy_utils::{peel_blocks, sym};
use itertools::Itertools as _;
use rustc_data_structures::fx::FxBuildHasher;
use rustc_hir::{TraitItem, TraitItemKind};
use rustc_infer::infer::TyCtxtInferExt as _;
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::adjustment::{Adjust, PointerCoercion};
use rustc_middle::ty::{self, CallerBoundsIterator as _, Clause, ExistentialPredicateStableCmpExt as _, Interner as _, Ty, TypingEnv, Unnormalized};
use rustc_trait_selection::traits::{Obligation, ObligationCause, ObligationCtxt};
use rustc_type_ir::elaborate::{elaborate, supertraits};

use crate::bodies::parameter;
use crate::gate::Gate;
use crate::origins::{expanded_externally, exported};
use crate::report::emit;
use crate::types::pointee;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    dynamic: Gate = Gate::language(tcx, shared.msrv, sym::trait_upcasting),
}; MANUAL_UPCAST: "trait methods returning `self` as an object of a supertrait or of `Any`");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_trait_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx TraitItem<'tcx>) {
        let (tcx, method) = (cx.tcx, item.owner_id.def_id);
        let (subtrait, method_id) = (tcx.parent(method.to_def_id()), method.to_def_id());
        if let TraitItemKind::Fn(signature, _) = item.kind
            && !expanded_externally(cx, item.span)
            && let sized = tcx.generics_require_sized_self(method_id)
            && (sized || self.dynamic.open())
            && !exported(cx, tcx.local_parent(method))
            && let raw = tcx.fn_sig(method).instantiate_identity().skip_normalization()
            && let resolved = raw.skip_binder()
            && matches!(resolved.inputs(), [_])
            && matches!(pointee(cx, resolved.output()).kind(), ty::Dynamic(..) | ty::Alias(..))
            && let mut bodies = tcx
                .local_trait_impls(subtrait)
                .iter()
                .filter_map(|implementation| tcx.impl_item_implementor_ids(implementation.to_def_id()).get(&method_id)?.as_local())
                .chain(tcx.defaultness(method).has_value().then_some(method))
            && let Some(first) = bodies.next()
            && iter::once(first).chain(bodies).all(|owner| {
                let body = tcx.hir_body_owned_by(owner);
                let value = peel_blocks(body.value);
                parameter(body, value) == Some(0) && tcx.typeck(owner).expr_adjustments(value).iter().any(|adjustment| matches!(adjustment.kind, Adjust::Pointer(PointerCoercion::Unsize)))
            })
            && let region = ty::Region::new_bound(tcx, ty::INNERMOST, ty::BoundRegion { var: ty::BoundVar::from_usize(raw.bound_vars().len()), kind: ty::BoundRegionKind::Anon })
            && let (declared, region) = tcx.liberate_late_bound_regions(
                method_id,
                ty::Binder::bind_with_vars((resolved, region), tcx.mk_bound_variable_kinds_from_iter(raw.bound_vars().iter().chain([ty::BoundVariableKind::Region(ty::BoundRegionKind::Anon)]))),
            )
            && let (infcx, param_env) = tcx.infer_ctxt().build_with_typing_env(TypingEnv::non_body_analysis(tcx, method_id))
            && let obligations = ObligationCtxt::new(&infcx)
            && let cause = ObligationCause::dummy()
            && let declared = obligations.normalize(&cause, param_env, Unnormalized::new(declared))
            && let ty::Dynamic(bounds, ..) = pointee(cx, declared.output()).kind()
            && let Some(supertrait) = bounds.principal_def_id()
            && supertrait != subtrait
            && (tcx.supertrait_def_ids(subtrait).any(|ancestor| ancestor == supertrait) || sized && tcx.is_diagnostic_item(sym::Any, supertrait))
            && (sized || tcx.is_dyn_compatible(subtrait))
            && let Some(coerce_unsized) = tcx.lang_items().coerce_unsized_trait()
            && let coercion = (declared.inputs()[0], declared.output())
            && let (receiver, output, param_env) = if sized {
                (coercion.0, coercion.1, param_env)
            } else {
                let principal = ty::TraitRef::identity(tcx, subtrait);
                let projections = supertraits(tcx, ty::Binder::dummy(principal))
                    .map(|bound| obligations.normalize(&cause, param_env, bound))
                    .flat_map(|bound| tcx.associated_items(bound.def_id()).in_definition_order().map(move |member| (bound, member)))
                    .filter(|(_, member)| member.can_have_equality_constraint(tcx) && !member.is_impl_trait_in_trait() && !tcx.generics_require_sized_self(member.def_id))
                    .map(|(bound, member)| {
                        let kind = if member.is_type() { ty::AliasTermKind::ProjectionTy { def_id: member.def_id } } else { ty::AliasTermKind::ProjectionConst { def_id: member.def_id } };
                        let alias = ty::AliasTerm::new_from_args(tcx, kind, bound.skip_binder().args);
                        bound.rebind(ty::ExistentialPredicate::Projection(ty::ExistentialProjection::erase_self_ty(tcx, ty::ProjectionClause {
                            projection_term: alias,
                            term: alias.to_term(tcx, ty::IsRigid::No),
                        })))
                    });
                let auto_traits = elaborate(tcx, param_env.caller_bounds().all_clauses_interned(tcx).iter())
                    .filter_only_self()
                    .filter_map(Clause::as_trait_clause)
                    .filter(|bound| bound.skip_binder().polarity == ty::ClausePolarity::Positive && bound.self_ty().skip_binder().is_self_param() && tcx.trait_is_auto(bound.def_id()))
                    .map(|bound| ty::Binder::dummy(ty::ExistentialPredicate::AutoTrait(bound.def_id())));
                let predicates = tcx.mk_poly_existential_predicates_from_iter(
                    iter::once(ty::Binder::dummy(ty::ExistentialPredicate::Trait(ty::ExistentialTraitRef::erase_self_ty(tcx, principal))))
                        .chain(projections)
                        .chain(auto_traits)
                        .unique_with_hasher(FxBuildHasher)
                        .sorted_by(|left, right| left.skip_binder().stable_cmp(tcx, &right.skip_binder())),
                );

                let object = Ty::new_dynamic(tcx, predicates, region);
                let args = ty::GenericArgs::for_item(tcx, method_id, |parameter, _| {
                    let argument = tcx.mk_param_from_def(parameter);
                    if argument.as_type().is_some_and(Ty::is_self_param) { object.into() } else { argument }
                });

                let conditions = tcx.clauses_of(method).instantiate_identity(tcx).clauses;
                let original = conditions.iter().copied().map(Unnormalized::skip_normalization);
                let substituted = original
                    .clone()
                    .filter(|clause| {
                        clause
                            .as_projection_clause()
                            .is_none_or(|bound| bound.skip_binder().projection_term.args.iter().flat_map(ty::GenericArg::walk).filter_map(ty::GenericArg::as_type).any(Ty::is_self_param))
                    })
                    .map(|clause| ty::EarlyBinder::bind(tcx, clause).instantiate(tcx, args).skip_normalization());
                let param_env = ty::ParamEnv::new(tcx, obligations.normalize(&cause, param_env, Unnormalized::new(elaborate(tcx, original.chain(substituted)).collect::<Vec<_>>())));
                let (receiver, output) = obligations.normalize(&cause, param_env, ty::EarlyBinder::bind(tcx, coercion).instantiate(tcx, args));
                (receiver, output, param_env)
            }
            && {
                obligations.register_obligation(Obligation::new(tcx, cause, param_env, ty::TraitRef::new(tcx, coerce_unsized, [receiver, output])));
                obligations.evaluate_obligations_error_on_ambiguity().no_errors() && obligations.resolve_regions(method, param_env, [receiver]).is_empty()
            }
        {
            let (name, subtrait) = (item.ident, tcx.item_name(subtrait));
            let supertrait = tcx.item_name(supertrait);
            let (message, help) = if sized {
                (
                    format!("`{name}` returns `self` as `dyn {supertrait}`, which an unsizing coercion converts"),
                    format!("delete the method and coerce the receiver to `dyn {supertrait}` at each call site"),
                )
            } else {
                (
                    format!("`{name}` returns `self` as `dyn {supertrait}`, which trait upcasting converts from `dyn {subtrait}`"),
                    format!("delete the method and coerce `dyn {subtrait}` to `dyn {supertrait}` at each call site{}", self.dynamic),
                )
            };
            emit(cx, MANUAL_UPCAST, item.hir_id(), signature.decl.output.span(), message, |diag| _ = diag.help(help));
        }
    }
}
