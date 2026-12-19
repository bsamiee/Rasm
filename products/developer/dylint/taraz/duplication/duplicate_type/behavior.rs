use core::cell::RefCell;
use core::iter;
use std::rc::Rc;

use clippy_utils::ty::implements_trait_with_env_from_iter;
use itertools::Either;
use rustc_ast::tokenstream::TokenTree;
use rustc_attr_ir::{AttrArgs, AttrItem, Attribute};
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_data_structures::sorted_map::SortedIndexMultiMap;
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{Expr, ExprKind};
use rustc_lint::LateContext;
use rustc_middle::ty::{self, AssocKind, Clause, EarlyBinder, Ty, TypeckResults, TypingEnv};
use rustc_span::Symbol;

use crate::duplication::equivalence::{Bodies, canonical, declaration, owner, substitute_types};

// --- [MODELS] --------------------------------------------------------------------------

struct Behavior<'tcx> {
    implementations: Vec<(DefId, LocalDefId)>,
    inherent: SortedIndexMultiMap<u32, Symbol, LocalDefId>,
    attributes: Vec<&'tcx AttrItem>,
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Behaviors<'cx, 'tcx> {
    cx: &'cx LateContext<'tcx>,
    bodies: &'cx Bodies<'tcx>,
    cache: RefCell<FxHashMap<LocalDefId, Rc<Behavior<'tcx>>>>,
    clauses: RefCell<FxHashMap<(LocalDefId, Option<Ty<'tcx>>), Rc<FxHashSet<Clause<'tcx>>>>>,
}

impl<'cx, 'tcx> Behaviors<'cx, 'tcx> {
    pub(crate) fn new(cx: &'cx LateContext<'tcx>, bodies: &'cx Bodies<'tcx>) -> Self { Self { cx, bodies, cache: RefCell::default(), clauses: RefCell::default() } }

    fn read(&self, item: LocalDefId) -> Rc<Behavior<'tcx>> {
        let tcx = self.cx.tcx;
        Rc::clone(self.cache.borrow_mut().entry(item).or_insert_with(|| {
            Rc::new(Behavior {
                implementations: self
                    .bodies
                    .implementations(tcx)
                    .get(&item)
                    .into_iter()
                    .flatten()
                    .copied()
                    .filter(|&(_, implementation)| !tcx.is_builtin_derived(implementation.to_def_id()))
                    .collect(),
                inherent: tcx
                    .inherent_impls(item)
                    .iter()
                    .filter_map(|implementation| implementation.as_local())
                    .flat_map(|implementation| {
                        tcx.hir_expect_item(implementation).expect_impl().items.iter().map(|&member| {
                            let member = tcx.hir_impl_item(member);
                            (member.ident.name, member.owner_id.def_id)
                        })
                    })
                    .collect(),
                attributes: iter::once(item.to_def_id())
                    .chain(tcx.adt_def(item).variants().iter().map(|variant| variant.def_id).filter(|&variant| variant != item.to_def_id()))
                    .chain(tcx.adt_def(item).all_fields().map(|field| field.did))
                    .filter_map(DefId::as_local)
                    .flat_map(|owner| tcx.hir_attrs(tcx.local_def_id_to_hir_id(owner)))
                    .filter_map(|attribute| match attribute {
                        Attribute::Tool(unparsed) | Attribute::DeriveHelper(unparsed) => Some(&**unparsed),
                        Attribute::Parsed(_) => None,
                    })
                    .collect(),
            })
        }))
    }

    fn clauses(&self, item: LocalDefId, owner: Option<Ty<'tcx>>) -> Rc<FxHashSet<Clause<'tcx>>> {
        let tcx = self.cx.tcx;
        Rc::clone(
            self.clauses
                .borrow_mut()
                .entry((item, owner))
                .or_insert_with(|| Rc::new(tcx.clauses_of(item).instantiate_identity(tcx).clauses.into_iter().map(|clause| declaration(tcx, clause.skip_normalization(), owner)).collect())),
        )
    }

    fn same_member(&self, first: LocalDefId, second: LocalDefId, first_owner: Option<Ty<'tcx>>, second_owner: Option<Ty<'tcx>>) -> bool {
        let tcx = self.cx.tcx;
        let [first_item, second_item] = [first, second].map(|item| tcx.associated_item(item));
        let differ = |first_typeck: &TypeckResults<'tcx>, first_expr: &Expr<'_>, second_typeck: &TypeckResults<'tcx>, second_expr: &Expr<'_>| {
            let (first_type, second_type) = (first_typeck.expr_ty(first_expr), second_typeck.expr_ty(second_expr));
            matches!((first_expr.kind, second_expr.kind), (ExprKind::Path(_), ExprKind::Path(_)))
                && first_type != second_type
                && canonical(tcx, first_type, first_owner) == canonical(tcx, second_type, second_owner)
        };
        first_item.tag() == second_item.tag()
            && tcx.visibility(first) == tcx.visibility(second)
            && first_item.defaultness(tcx) == second_item.defaultness(tcx)
            && self.clauses(first, first_owner) == self.clauses(second, second_owner)
            && declaration(tcx, tcx.type_of(tcx.local_parent(first)).instantiate_identity().skip_normalization(), first_owner)
                == declaration(tcx, tcx.type_of(tcx.local_parent(second)).instantiate_identity().skip_normalization(), second_owner)
            && match first_item.kind {
                AssocKind::Fn { .. } =>
                    declaration(tcx, first_owner, None) == declaration(tcx, owner(tcx, first), None)
                        && declaration(tcx, second_owner, None) == declaration(tcx, owner(tcx, second), None)
                        && self.bodies.callable(tcx, first).zip(self.bodies.callable(tcx, second)).is_some_and(|(first, second)| first == second)
                        && self.bodies.equal(self.cx, first, second, &differ, |first, second| first == second).is_some(),
                AssocKind::Const { .. } | AssocKind::Type { .. } =>
                    declaration(tcx, tcx.type_of(first).instantiate_identity().skip_normalization(), first_owner)
                        == declaration(tcx, tcx.type_of(second).instantiate_identity().skip_normalization(), second_owner)
                        && (!matches!(first_item.kind, AssocKind::Const { .. }) || self.bodies.equal(self.cx, first, second, &differ, |first, second| first == second).is_some()),
            }
    }

    fn same_impl(&self, left: LocalDefId, right: LocalDefId, left_owner: Option<Ty<'tcx>>, right_owner: Option<Ty<'tcx>>) -> bool {
        let tcx = self.cx.tcx;
        let [left_header, right_header] = [left, right].map(|item| tcx.impl_trait_header(item));
        let [left_members, right_members] = [left, right].map(|held| tcx.hir_expect_item(held).expect_impl().items);
        let right_items = tcx.associated_items(right);
        declaration(tcx, left_header.trait_ref.instantiate_identity(), left_owner) == declaration(tcx, right_header.trait_ref.instantiate_identity(), right_owner)
            && left_header.polarity == right_header.polarity
            && left_header.safety == right_header.safety
            && left_header.constness == right_header.constness
            && tcx.defaultness(left) == tcx.defaultness(right)
            && self.clauses(left, left_owner) == self.clauses(right, right_owner)
            && left_members.len() == right_members.len()
            && left_members.iter().all(|&member| {
                let member = tcx.hir_impl_item(member);
                let named = match tcx.associated_item(member.owner_id).opt_name() {
                    None => Either::Left(right_items.in_definition_order().filter(|item| item.opt_name().is_none() && !item.is_impl_trait_in_trait())),
                    Some(name) => Either::Right(right_items.filter_by_name_unhygienic(name)),
                };
                named.filter_map(|item| item.def_id.as_local()).any(|other| self.same_member(member.owner_id.def_id, other, left_owner, right_owner))
            })
    }

    pub(crate) fn distinct(&self, left: LocalDefId, right: LocalDefId) -> bool {
        let tcx = self.cx.tcx;
        let [left_owner, right_owner] = [left, right].map(|item| Some(tcx.type_of(item).instantiate_identity().skip_normalization()));
        let (left_behavior, right_behavior) = (self.read(left), self.read(right));
        let (left_impls, right_impls) = (&left_behavior.implementations, &right_behavior.implementations);
        let (left_tools, right_tools) = (&left_behavior.attributes, &right_behavior.attributes);
        let same_tools = left_tools.len() == right_tools.len()
            && iter::zip(left_tools, right_tools).all(|(left_tool, right_tool)| {
                left_tool.path.segments == right_tool.path.segments
                    && match (&left_tool.args, &right_tool.args) {
                        (AttrArgs::Empty, AttrArgs::Empty) => true,
                        (AttrArgs::Delimited(left_args), AttrArgs::Delimited(right_args)) =>
                            left_args.delim == right_args.delim && left_args.tokens.iter().eq_by(right_args.tokens.iter(), TokenTree::eq_unspanned),
                        (AttrArgs::Eq { expr: left_value, .. }, AttrArgs::Eq { expr: right_value, .. }) => left_value.kind == right_value.kind,
                        (AttrArgs::Empty | AttrArgs::Delimited(_) | AttrArgs::Eq { .. }, _) => false,
                    }
            });
        !same_tools
            || left_impls.len() != right_impls.len()
            || left_impls
                .iter()
                .any(|&(implemented, implementation)| !right_impls.iter().any(|&(other, counterpart)| implemented == other && self.same_impl(implementation, counterpart, left_owner, right_owner)))
            || left_behavior.inherent.len() != right_behavior.inherent.len()
            || left_behavior.inherent.iter().any(|(&name, &member)| !right_behavior.inherent.get_by_key(name).any(|&counterpart| self.same_member(member, counterpart, left_owner, right_owner)))
    }

    pub(crate) fn can_alias(&self, item: LocalDefId, owner: Ty<'tcx>) -> bool {
        let tcx = self.cx.tcx;
        let behavior = self.read(item);
        let replacement = EarlyBinder::bind(tcx, owner);
        behavior.attributes.is_empty()
            && behavior.inherent.is_empty()
            && behavior.implementations.is_empty()
            && self
                .bodies
                .implementations(tcx)
                .get(&item)
                .into_iter()
                .flatten()
                .map(|&(_, implementation)| (TypingEnv::non_body_analysis(tcx, implementation), tcx.impl_trait_ref(implementation).instantiate_identity().skip_normalization()))
                .map(|(typing_env, trait_ref)| {
                    (
                        typing_env,
                        substitute_types(tcx, trait_ref, |held| match held.kind() {
                            &ty::Adt(adt, args) if adt.did() == item.to_def_id() => Some(replacement.instantiate(tcx, args).skip_normalization()),
                            _ => None,
                        }),
                    )
                })
                .all(|(typing_env, replaced)| implements_trait_with_env_from_iter(tcx, typing_env, replaced.self_ty(), replaced.def_id, None, replaced.args.iter().skip(1)))
    }
}
