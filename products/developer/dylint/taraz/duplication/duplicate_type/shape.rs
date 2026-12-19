use core::cmp::Ordering;
use core::iter;

use itertools::Itertools as _;
use rustc_data_structures::fx::{FxHashMap, FxIndexMap};
use rustc_hir::def_id::{DefId, LocalDefId, ModId};
use rustc_middle::middle::privacy::Level;
use rustc_middle::ty::{self, AdtKind, GenericArg, GenericArgKind, GenericArgs, Ty, TyCtxt, TypeVisitableExt as _, Unnormalized, VariantDef};
use rustc_trait_selection::regions::test_region_obligations;
use rustc_trait_selection::traits::{Obligation, ObligationCause, ObligationCtxt};

use crate::duplication::equivalence::normalized;

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Case<'tcx> {
    pub(crate) variant: &'tcx VariantDef,
    pub(crate) fields: Vec<(&'tcx ty::FieldDef, Ty<'tcx>)>,
    discriminant: Option<u128>,
}

pub(crate) struct Shape<'tcx> {
    pub(crate) item: DefId,
    pub(crate) cases: Vec<Case<'tcx>>,
}

impl<'tcx> Shape<'tcx> {
    pub(crate) fn record(&self) -> bool { matches!(&self.cases, [case] if case.variant.def_id == self.item) }

    pub(crate) fn unit(&self) -> bool { !self.record() && self.cases.iter().all(|case| case.fields.is_empty()) }

    pub(crate) fn read(tcx: TyCtxt<'tcx>, item: DefId) -> Option<Self> {
        let adt = tcx.adt_def(item);
        (!adt.variant_list_has_applicable_non_exhaustive() && !adt.variants().iter().any(VariantDef::field_list_has_applicable_non_exhaustive)).then_some(())?;
        let cases = match adt.adt_kind() {
            AdtKind::Enum if !adt.variants().is_empty() => adt
                .discriminants(tcx)
                .map(|(index, discriminant)| {
                    let variant = adt.variant(index);
                    Some(Case { variant, fields: fields(tcx, item, variant)?, discriminant: Some(discriminant.val) })
                })
                .collect::<Option<Vec<_>>>()
                .map(|cases| cases.into_iter().sorted_unstable_by(|left, right| left.variant.name.as_str().cmp(right.variant.name.as_str())).collect()),
            AdtKind::Struct
                if let variant = adt.non_enum_variant()
                    && variant.ctor.is_none()
                    && variant.fields.len() > 1
                    && (item.is_local() || variant.fields.iter().all(|field| field.vis.is_public())) =>
                Some(vec![Case { variant, fields: fields(tcx, item, variant)?, discriminant: None }]),
            AdtKind::Enum | AdtKind::Struct | AdtKind::Union => None,
        }?;
        Some(Self { item, cases })
    }
}

pub(crate) struct Comparison<'tcx> {
    tcx: TyCtxt<'tcx>,
    pair: (LocalDefId, DefId),
    bound: FxHashMap<u32, GenericArg<'tcx>>,
    differences: Option<(FxIndexMap<Ty<'tcx>, Ty<'tcx>>, FxHashMap<Ty<'tcx>, Ty<'tcx>>)>,
    shared: bool,
}

impl<'tcx> Comparison<'tcx> {
    pub(crate) fn new(tcx: TyCtxt<'tcx>, pair: (LocalDefId, DefId), lenient: bool) -> Self {
        Self { tcx, pair, bound: FxHashMap::default(), differences: lenient.then(Default::default), shared: false }
    }

    pub(crate) fn field(&mut self, (left_field, source_ty): (&ty::FieldDef, Ty<'tcx>), (right_field, target_ty): (&ty::FieldDef, Ty<'tcx>)) -> bool {
        let tcx = self.tcx;
        let defaulted = |left_default: Option<DefId>, right_default: Option<DefId>| match (left_default, right_default) {
            (None, None) => true,
            (Some(left_value), Some(right_value)) => {
                matches!((tcx.const_eval_poly(left_value), tcx.const_eval_poly(right_value)), (Ok(left_value), Ok(right_value)) if left_value == right_value)
            }
            (Some(_), None) | (None, Some(_)) => false,
        };
        let compatible = right_field.vis.partial_cmp(left_field.vis, tcx).is_some_and(Ordering::is_ge)
            && left_field.safety == right_field.safety
            && left_field.mut_restriction == right_field.mut_restriction
            && defaulted(left_field.value, right_field.value);
        let identity = |item: DefId| GenericArgs::identity_for_item(tcx, item);
        let arguments = |(source, target): (Ty<'tcx>, Ty<'tcx>)| (GenericArg::from(source), GenericArg::from(target));
        let mut first = Some(arguments((source_ty, target_ty)));
        let mut pending = Vec::new();
        let differences = &mut self.differences;
        let mut differing = |left, right| {
            let (forward, backward) = differences.as_mut()?;
            (*forward.entry(left).or_insert(right) == right && *backward.entry(right).or_insert(left) == left).then_some(false)
        };
        let matched = |equal: bool| equal.then_some(true);
        let mut compared = iter::from_fn(|| {
            let (left, right) = first.take().or_else(|| pending.pop())?;
            let bind = |bound: &mut FxHashMap<_, _>, index| matched(*bound.entry(index).or_insert(left) == left);
            Some(match (left.kind(), right.kind()) {
                _ if left == right && !right.has_param() => Some(true),
                (GenericArgKind::Lifetime(_), GenericArgKind::Lifetime(right)) if let ty::ReEarlyParam(param) = right.kind() => bind(&mut self.bound, param.index),
                (GenericArgKind::Const(_), GenericArgKind::Const(right)) if let ty::ConstKind::Param(param) = right.kind() => bind(&mut self.bound, param.index),
                (GenericArgKind::Type(left_ty), GenericArgKind::Type(right_ty)) => match (left_ty.kind(), right_ty.kind()) {
                    (_, ty::Param(param)) => bind(&mut self.bound, param.index),
                    (ty::Adt(left_adt, left_args), ty::Adt(right_adt, right_args)) if left_adt == right_adt => {
                        pending.extend(iter::zip(*left_args, *right_args).rev());
                        Some(true)
                    }
                    (ty::Adt(left_adt, left_args), ty::Adt(right_adt, right_args)) if (left_adt.did(), right_adt.did()) == (self.pair.0.to_def_id(), self.pair.1) =>
                        matched(*left_args == identity(left_adt.did()) && *right_args == identity(right_adt.did())),
                    (&ty::Ref(left_region, left_inner, left_mutability), &ty::Ref(right_region, right_inner, right_mutability)) if left_mutability == right_mutability => {
                        pending.extend([(left_inner.into(), right_inner.into()), (left_region.into(), right_region.into())]);
                        Some(true)
                    }
                    (&ty::RawPtr(left_inner, left_mutability), &ty::RawPtr(right_inner, right_mutability)) if left_mutability == right_mutability => {
                        pending.push((left_inner.into(), right_inner.into()));
                        Some(true)
                    }
                    (&ty::Slice(left_inner), &ty::Slice(right_inner)) => {
                        pending.push((left_inner.into(), right_inner.into()));
                        Some(true)
                    }
                    (&ty::Array(left_inner, left_length), &ty::Array(right_inner, right_length)) => {
                        pending.extend([(left_inner.into(), right_inner.into()), (left_length.into(), right_length.into())]);
                        Some(true)
                    }
                    (ty::Tuple(left_items), ty::Tuple(right_items)) if left_items.len() == right_items.len() => {
                        pending.extend(iter::zip(left_items.iter(), right_items.iter()).rev().map(arguments));
                        Some(true)
                    }
                    _ => differing(left_ty, right_ty),
                },
                _ => matched(left == right),
            })
        });
        let equal = compatible.then(|| compared.try_fold(true, |shared, step| Some(step? && shared))).flatten();
        self.shared |= equal == Some(true);
        equal.is_some()
    }

    pub(crate) fn fields(&mut self, left: &[(&ty::FieldDef, Ty<'tcx>)], right: &[(&ty::FieldDef, Ty<'tcx>)]) -> bool {
        left.len() == right.len() && iter::zip(left, right).all(|(&left, &right)| left.0.name == right.0.name && self.field(left, right))
    }

    pub(crate) fn shapes(&mut self, left: &Shape<'tcx>, right: &Shape<'tcx>) -> Option<Ty<'tcx>> {
        (left.record() == right.record()
            && nameable_visibility(self.tcx, right.item).partial_cmp(nameable_visibility(self.tcx, left.item), self.tcx).is_some_and(Ordering::is_ge)
            && self.tcx.adt_def(left.item).repr().equal_up_to_seed(&self.tcx.adt_def(right.item).repr())
            && self.tcx.adt_def(left.item).is_variant_list_non_exhaustive() == self.tcx.adt_def(right.item).is_variant_list_non_exhaustive()
            && left.cases.len() == right.cases.len()
            && iter::zip(&left.cases, &right.cases).all(|(left_case, right_case)| {
                (left.record() || left_case.variant.name == right_case.variant.name)
                    && left_case.variant.ctor_kind() == right_case.variant.ctor_kind()
                    && left_case.variant.is_field_list_non_exhaustive() == right_case.variant.is_field_list_non_exhaustive()
                    && left_case.discriminant == right_case.discriminant
                    && self.fields(&left_case.fields, &right_case.fields)
            }))
        .then(|| self.well_formed())?
    }

    pub(crate) fn converted(&mut self, pairs: &FxHashMap<DefId, DefId>) -> bool {
        let tcx = self.tcx;
        let (target, source) = (self.pair.0.to_def_id(), self.pair.1);
        let [target_adt, source_adt] = [target, source].map(|item| tcx.adt_def(item));
        let mut matched = |built: &'tcx VariantDef, read: &'tcx VariantDef| {
            built.is_field_list_non_exhaustive() == read.is_field_list_non_exhaustive()
                && fields(tcx, target, built).zip(fields(tcx, source, read)).is_some_and(|(left, right)| iter::zip(left, right).all(|(left, right)| self.field(left, right)))
        };
        target_adt.repr().equal_up_to_seed(&source_adt.repr())
            && nameable_visibility(tcx, source).partial_cmp(nameable_visibility(tcx, target), tcx).is_some_and(Ordering::is_ge)
            && target_adt.is_variant_list_non_exhaustive() == source_adt.is_variant_list_non_exhaustive()
            && match target_adt.adt_kind() {
                AdtKind::Enum => pairs.iter().all(|(&target_case, &source_case)| {
                    let (target_index, source_index) = (target_adt.variant_index_with_id(target_case), source_adt.variant_index_with_id(source_case));
                    let (left, right) = (target_adt.discriminant_for_variant(tcx, target_index), source_adt.discriminant_for_variant(tcx, source_index));
                    (left.val, left.ty) == (right.val, right.ty) && matched(target_adt.variant(target_index), source_adt.variant(source_index))
                }),
                AdtKind::Struct | AdtKind::Union => iter::zip(target_adt.variants().iter(), source_adt.variants().iter())
                    .all(|(built, read)| iter::zip(&built.fields, &read.fields).all(|(left, right)| pairs.get(&left.did) == Some(&right.did)) && matched(built, read)),
            }
            && self.well_formed().is_some()
    }

    pub(crate) fn well_formed(&self) -> Option<Ty<'tcx>> {
        let tcx = self.tcx;
        let (source, target) = self.pair;
        let declared = tcx.generics_of(target);
        let args = declared.own_params.iter().try_fold(Vec::with_capacity(declared.count()), |mut args, param| {
            args.push(self.bound.get(&param.index).copied().or_else(|| param.default_value(tcx).map(|default| default.instantiate(tcx, args.as_slice()).skip_normalization()))?);
            Some(args)
        })?;
        let held = Ty::new_adt(tcx, tcx.adt_def(target), tcx.mk_args(&args));
        let param_env = tcx.param_env(source);
        let implied = tcx.assumed_wf_types(source).iter().map(|&(ty, _)| ty).collect();
        test_region_obligations(tcx, source, param_env, &implied, |infcx| {
            let ocx = ObligationCtxt::new(infcx);
            ocx.register_obligation(Obligation::new(tcx, ObligationCause::dummy(), param_env, ty::Binder::dummy(ty::ClauseKind::WellFormed(held.into()))));
            ocx.evaluate_obligations_error_on_ambiguity().no_errors().ok_or(())
        })
        .then_some(held)
    }

    pub(crate) const fn shared(&self) -> bool { self.shared }

    pub(crate) fn into_differences(self) -> Option<FxIndexMap<Ty<'tcx>, Ty<'tcx>>> { self.differences.map(|(forward, _)| forward) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn nameable_visibility(tcx: TyCtxt<'_>, item: DefId) -> ty::Visibility<ModId> {
    item.as_local().map_or_else(
        || tcx.visibility(item),
        |local| {
            tcx.effective_visibilities(())
                .effective_vis(local)
                .map_or_else(|| ty::Visibility::Restricted(tcx.parent_module_from_def_id(local)), |visibility| *visibility.at_level(Level::Reexported))
                .to_mod_id()
        },
    )
}

pub(crate) fn fields<'tcx>(tcx: TyCtxt<'tcx>, owner: DefId, variant: &'tcx VariantDef) -> Option<Vec<(&'tcx ty::FieldDef, Ty<'tcx>)>> {
    let args = GenericArgs::identity_for_item(tcx, owner);
    let declared = tcx.mk_type_list_from_iter(variant.fields.iter().map(|field| field.ty(tcx, args).skip_normalization()));
    let held = normalized(tcx, owner, Unnormalized::new(declared))?;
    Some(iter::zip(variant.fields.iter(), held.iter()).collect())
}
