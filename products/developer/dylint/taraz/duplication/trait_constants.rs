use core::iter;
use core::ops::ControlFlow;
use std::rc::Rc;

use clippy_utils::peel_blocks;
use clippy_utils::res::MaybeQPath as _;
use clippy_utils::source::snippet;
use itertools::{Either, Itertools as _};
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{Expr, HirId, Lifetime, LifetimeKind, Path, QPath};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::hir::nested_filter;
use rustc_middle::mir;
use rustc_middle::ty::{self, AssocKind, Binder, CallerBoundsIterator as _, Clause, EarlyBinder, TraitRef, Ty, TyCtxt, TypeckResults};
use rustc_span::{Span, Symbol};
use rustc_trait_selection::regions::test_region_obligations;
use rustc_trait_selection::traits::{ObligationCause, ObligationCtxt};
use rustc_type_ir::Upcast as _;
use rustc_type_ir::elaborate::elaborate;

use crate::duplication::equivalence::{Bodies, canonical, normalized, ordered_groups, resolved_item};
use crate::origins::{expanded_externally, exported};
use crate::report::emit;

// --- [TYPES] ---------------------------------------------------------------------------

struct Declaration<'tcx> {
    tcx: TyCtxt<'tcx>,
    body: Span,
    module: DefId,
    generics: FxHashSet<Symbol>,
    parameters: FxHashMap<DefId, ty::GenericArg<'tcx>>,
    self_owner: Option<(DefId, HirId)>,
}

impl<'tcx> Visitor<'tcx> for Declaration<'tcx> {
    type NestedFilter = nested_filter::All;
    type Result = ControlFlow<()>;

    fn maybe_tcx(&mut self) -> TyCtxt<'tcx> { self.tcx }

    fn visit_qpath(&mut self, qpath: &'tcx QPath<'tcx>, id: HirId, _span: Span) -> Self::Result {
        let available = |resolved| match resolved {
            Res::Def(DefKind::TyParam | DefKind::ConstParam, item) => self.parameters.contains_key(&item) || self.body.contains(self.tcx.def_span(item)),
            Res::SelfTyAlias { alias_to: item, .. } | Res::SelfTyParam { trait_: item } | Res::SelfCtor(item) => self.self_owner == Some((item, id)) || self.body.contains(self.tcx.def_span(item)),
            Res::Def(_, item) => self.tcx.visibility(item).is_accessible_from(self.module, self.tcx),
            Res::PrimTy(_) | Res::Local(_) => true,
            Res::ToolMod | Res::OpenMod(_) | Res::NonMacroAttr(_) | Res::Err => false,
        };
        let usable = match qpath {
            QPath::Resolved(_, resolved) => {
                let local = matches!(resolved.res, Res::Local(_))
                    || resolved.res.opt_def_id().is_some_and(|item| self.parameters.contains_key(&item) || self.body.contains(self.tcx.def_span(item)))
                    || matches!(resolved.res, Res::SelfTyAlias { .. } | Res::SelfTyParam { .. } | Res::SelfCtor(_)) && available(resolved.res);
                let unchanged = local || resolved.segments.iter().take(1).all(|segment| !self.generics.contains(&segment.ident.name));
                let scoped = resolved.segments.iter().all(|segment| match segment.res {
                    Res::Def(DefKind::TyParam | DefKind::ConstParam, _) | Res::SelfTyAlias { .. } | Res::SelfTyParam { .. } | Res::SelfCtor(_) => available(segment.res),
                    _ => true,
                });
                unchanged && scoped && available(resolved.res)
            }
            QPath::TypeRelative(..) => true,
        };
        if usable { intravisit::walk_qpath(self, qpath, id) } else { ControlFlow::Break(()) }
    }

    fn visit_lifetime(&mut self, lifetime: &'tcx Lifetime) -> Self::Result {
        if let LifetimeKind::Param(item) = lifetime.kind
            && !self.parameters.contains_key(&item.to_def_id())
            && !self.body.contains(self.tcx.def_span(item))
        {
            ControlFlow::Break(())
        } else {
            intravisit::walk_lifetime(self, lifetime)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|_, shared| Pass<'tcx> {
    bodies: Rc<Bodies<'tcx>> = shared.bodies.clone(),
}; DUPLICATE_TRAIT_CONSTANT: "trait constants that every impl sets to the same value");

impl<'tcx> LateLintPass<'tcx> for Pass<'tcx> {
    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let tcx = cx.tcx;
        let bodies = &self.bodies;
        let never = |_: &TypeckResults<'tcx>, _: &Expr<'_>, _: &TypeckResults<'tcx>, _: &Expr<'_>| false;
        let identical = |left: Ty<'tcx>, right: Ty<'tcx>| left == right;
        let provided = tcx
            .hir_crate_items(())
            .definitions()
            .filter(|&item| tcx.def_kind(item) == DefKind::AssocConst && !expanded_externally(cx, tcx.def_span(item)))
            .filter_map(|item| Some((tcx.trait_item_of(item).and_then(DefId::as_local)?, item)));
        let (valued, written): (Vec<_>, Vec<_>) = ordered_groups(provided)
            .filter_map(|(declared, constants)| {
                let &first = constants.first()?;
                let trait_id = tcx.parent(declared.to_def_id());
                let declared_type = normalized(tcx, declared.to_def_id(), tcx.type_of(declared).instantiate_identity())?;
                let compatible = |constant: LocalDefId| {
                    normalized(tcx, constant.to_def_id(), tcx.type_of(constant).instantiate_identity()).is_some_and(|actual| canonical(tcx, actual, None) == canonical(tcx, declared_type, None))
                };
                let open = !exported(cx, declared) || matches!(tcx.trait_def(trait_id).impl_restriction, ty::RestrictionKind::Restricted(..));
                (matches!(tcx.associated_item(declared).kind, AssocKind::Const { .. })
                    && constants.len() > 1
                    && tcx.local_trait_impls(trait_id).len() == constants.len()
                    && constants.iter().copied().all(compatible))
                .then_some((declared, constants, first, trait_id, declared_type, open))
            })
            .partition_map(|candidate| match candidate.4.kind() {
                ty::Bool | ty::Char | ty::Int(_) | ty::Uint(_) => Either::Left(candidate),
                _ => Either::Right(candidate),
            });

        let evaluated = valued.into_iter().filter_map(|(declared, constants, first, _, declared_type, open)| {
            let value = tcx.const_eval_poly(first.to_def_id()).ok()?;
            (constants.iter().skip(1).all(|&constant| tcx.const_eval_poly(constant.to_def_id()).ok() == Some(value))
                && (open || tcx.hir_maybe_body_owned_by(declared).is_some() && tcx.const_eval_poly(declared.to_def_id()).ok() == Some(value)))
            .then(|| (declared, mir::Const::Val(value, declared_type).to_string(), constants))
        });

        let rendered = written.into_iter().filter_map(|(declared, constants, first, trait_id, declared_type, open)| {
            (constants.array_windows().all(|&[earlier, later]| bodies.equal(cx, earlier, later, never, identical).is_some())
                && (open || tcx.hir_maybe_body_owned_by(declared).is_some() && bodies.equal(cx, declared, first, never, identical).is_some()))
            .then_some(())?;
            let body = tcx.hir_body_owned_by(first).value;
            let module = tcx.parent_module_from_def_id(declared);
            let generics =
                iter::successors(Some(declared.to_def_id()), |&item| tcx.generics_of(item).parent).flat_map(|item| &tcx.generics_of(item).own_params).map(|parameter| parameter.name).collect();
            let implementation = tcx.parent(first.to_def_id());
            let implemented = tcx.impl_trait_header(implementation).trait_ref.instantiate_identity().skip_normalization();
            let identity: Clause<'tcx> = Binder::dummy(TraitRef::identity(tcx, trait_id)).upcast(tcx);
            let available = elaborate(tcx, tcx.param_env(declared).caller_bounds().all_clauses_interned(tcx).iter().chain([identity])).collect::<FxHashSet<_>>();
            let parameters = iter::zip(&tcx.generics_of(trait_id).own_params, implemented.args)
                .cartesian_product(&tcx.generics_of(implementation).own_params)
                .filter(|&((declaration, argument), source)| source.name == declaration.name && tcx.mk_param_from_def(source) == argument)
                .map(|((declaration, _), source)| (source.def_id, tcx.mk_param_from_def(declaration)))
                .collect::<FxHashMap<_, _>>();
            let inherited: Option<(Option<HirId>, Ty<'tcx>)> = try {
                let (qpath, initializer) = peel_blocks(body).opt_qpath()?;
                let typeck = tcx.typeck(tcx.typeck_root_def_id_local(first));
                let called = typeck.qpath_res(qpath, initializer).opt_def_id()?;
                let (member, arguments) = resolved_item(tcx, called, typeck.node_args(initializer))?;
                let trait_owner = tcx.opt_associated_item(member)?.trait_container(tcx)?;
                let rebased = ty::GenericArgs::for_item(tcx, implementation, |parameter, _| parameters.get(&parameter.def_id).copied().unwrap_or_else(|| tcx.mk_param_from_def(parameter)));
                let arguments = EarlyBinder::bind(tcx, arguments).instantiate(tcx, rebased).skip_normalization();
                let (self_res, self_node) = match qpath {
                    QPath::Resolved(Some(held), _) | QPath::TypeRelative(held, _) => (held.res(typeck), held.hir_id),
                    QPath::Resolved(None, Path { segments: [leading, ..], .. }) => (leading.res, initializer),
                    QPath::Resolved(None, _) => (Res::Err, initializer),
                };
                let self_path = matches!(self_res, Res::SelfTyAlias { alias_to, .. } | Res::SelfTyParam { trait_: alias_to } if alias_to == implementation).then_some(self_node);
                let required = TraitRef::from_assoc(tcx, trait_owner, arguments);
                let required = self_path.map_or(required, |_| required.with_replaced_self_ty(tcx, tcx.types.self_param));
                let symbolic = available.iter().filter_map(|clause| clause.as_trait_clause()?.no_bound_vars()).map(|predicate| predicate.trait_ref).find(|&bound| bound == required)?;
                let symbolic_arguments = arguments.rebase_onto(tcx, trait_owner, symbolic.args);
                let output = normalized(tcx, declared.to_def_id(), tcx.type_of(member).instantiate(tcx, symbolic_arguments))?;
                tcx.clauses_of(member).instantiate_own(tcx, symbolic_arguments).all(|(clause, _)| available.contains(&clause.skip_normalization())).then_some((self_path, output))?
            };
            let param_env = tcx.param_env(declared);
            let inherited = match inherited {
                Some((_, output))
                    if output != declared_type
                        && !test_region_obligations(tcx, declared, param_env, &tcx.assumed_wf_types(declared).iter().map(|&(held, _)| held).collect(), |infcx| {
                            let obligations = ObligationCtxt::new(infcx);
                            obligations.sub(&ObligationCause::dummy(), param_env, output, declared_type).map_err(drop)?;
                            obligations.evaluate_obligations_error_on_ambiguity().no_errors().ok_or(())
                        }) =>
                    None,
                inherited => inherited.map(|(self_path, _)| self_path),
            };
            let parameters = if inherited.is_some() { parameters } else { FxHashMap::default() };
            let mut declaration = Declaration { tcx, body: body.span, module: module.to_def_id(), generics, parameters, self_owner: inherited.flatten().map(|node| (implementation, node)) };
            (tcx.parent_module_from_def_id(first) == module && declaration.visit_expr(body).is_continue()).then(|| (declared, snippet(cx, body.span, "..").into_owned(), constants))
        });

        evaluated.chain(rendered).for_each(|(declared, value, constants)| {
            let (name, owner) = (tcx.item_name(declared), tcx.item_name(tcx.parent(declared.to_def_id())));
            emit(cx, DUPLICATE_TRAIT_CONSTANT, tcx.local_def_id_to_hir_id(declared), tcx.def_span(declared), format!("every `{owner}` impl sets `{name}` to `{value}`"), |diag| {
                diag.span_note(constants.iter().map(|&constant| tcx.def_span(constant)).collect::<Vec<_>>(), "set here");
                diag.help(format!("set the default of `{owner}::{name}` to `{value}` and delete `{name}` from each impl"));
            });
        });
    }
}
