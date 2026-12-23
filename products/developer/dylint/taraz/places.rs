use core::iter;

use clippy_utils::get_expr_use_site;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _};
use clippy_utils::ty::is_copy;
use itertools::Either;
use rustc_abi::FieldIdx;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::pat_util::EnumerateAndAdjustIterator as _;
use rustc_hir::{Expr, ExprKind, HirId, Mutability, Node, Pat, PatKind, UnOp};
use rustc_hir_typeck::expr_use_visitor::{Delegate, ExprUseVisitor, PlaceBase, PlaceWithHirId};
use rustc_lint::LateContext;
use rustc_middle::mir::FakeReadCause;
use rustc_middle::ty::adjustment::{Adjust, AutoBorrow, DerefAdjustKind};
use rustc_middle::ty::{self, TyCtxt, TypeckResults};
use rustc_span::{Span, Symbol};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum Place {
    Field(LocalDefId),
    Static(LocalDefId),
    Local(HirId),
    Parameter(HirId),
}

impl Place {
    pub(crate) fn hir_id(self, cx: &LateContext<'_>) -> HirId {
        match self {
            Self::Field(item) | Self::Static(item) => cx.tcx.local_def_id_to_hir_id(item),
            Self::Local(binding) | Self::Parameter(binding) => binding,
        }
    }

    pub(crate) fn name(self, cx: &LateContext<'_>) -> Symbol { cx.tcx.hir_name(self.hir_id(cx)) }

    pub(crate) fn span(self, cx: &LateContext<'_>) -> Span {
        match self {
            Self::Field(item) | Self::Static(item) => cx.tcx.def_span(item),
            Self::Local(binding) | Self::Parameter(binding) => cx.tcx.hir_span(binding),
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) enum Access<'tcx> {
    Copied,
    Borrowed,
    Moved,
    Mutated,
    Assigned(&'tcx Expr<'tcx>),
}

impl Access<'_> {
    pub(crate) const fn writes(self) -> bool {
        match self {
            Self::Mutated | Self::Assigned(_) => true,
            Self::Copied | Self::Borrowed | Self::Moved => false,
        }
    }
}

struct TemporaryDrops<'cx, 'tcx> {
    cx: &'cx LateContext<'tcx>,
    found: bool,
}

impl<'tcx> TemporaryDrops<'_, 'tcx> {
    fn borrowed(&mut self, place: &PlaceWithHirId<'tcx>) { self.found = self.found || place.place.base == PlaceBase::Rvalue && place.place.base_ty.needs_drop(self.cx.tcx, self.cx.typing_env()); }
}

impl<'tcx> Delegate<'tcx> for TemporaryDrops<'_, 'tcx> {
    fn consume(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}
    fn use_cloned(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}
    fn borrow(&mut self, place_with_id: &PlaceWithHirId<'tcx>, _: HirId, _: ty::BorrowKind) { self.borrowed(place_with_id); }
    fn mutate(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}
    fn bind(&mut self, binding_place: &PlaceWithHirId<'tcx>, _: HirId) {
        self.found = self.found
            || binding_place.place.ty().needs_drop(self.cx.tcx, self.cx.typing_env())
                && self.cx.tcx.hir_parent_iter(binding_place.hir_id).find_map(|(_, node)| match node {
                    Node::LetStmt(local) => Some(local.super_.is_some()),
                    Node::Arm(_) | Node::Expr(_) => Some(false),
                    _ => None,
                }) == Some(true);
    }
    fn fake_read(&mut self, place_with_id: &PlaceWithHirId<'tcx>, _: FakeReadCause, _: HirId) { self.borrowed(place_with_id); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXPRESSIONS]

pub(crate) fn access<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Access<'tcx> {
    let typeck = cx.typeck_results();
    let analyze = |current: &'tcx Expr<'tcx>| {
        let site = get_expr_use_site(cx.tcx, typeck, current.span.ctxt(), current);
        let used = if let Node::Expr(used) = site.node { Some(used) } else { None };

        let borrowed = site
            .adjustments
            .iter()
            .find_map(|adjustment| match adjustment.kind {
                Adjust::Borrow(AutoBorrow::Ref(borrow)) => Some(Mutability::from(borrow)),
                Adjust::Borrow(AutoBorrow::RawPtr(mutability) | AutoBorrow::Pin(mutability)) | Adjust::GenericReborrow(mutability) => Some(mutability),
                Adjust::Deref(DerefAdjustKind::Overloaded(deref)) => Some(deref.mutbl),
                Adjust::Deref(DerefAdjustKind::Builtin | DerefAdjustKind::Pin) | Adjust::NeverToAny | Adjust::Pointer(_) => None,
            })
            .or_else(|| if let ExprKind::AddrOf(_, mutability, _) = used?.kind { Some(mutability) } else { None });

        match (borrowed, used.map(|used| (used, used.kind))) {
            (Some(Mutability::Mut), _) => Either::Right(Access::Mutated),
            (Some(Mutability::Not), _) => Either::Right(Access::Borrowed),
            (None, Some((_, ExprKind::Assign(target, value, _)))) if target.hir_id == site.child_id => Either::Right(Access::Assigned(value)),
            (None, Some((_, ExprKind::AssignOp(_, target, _)))) if target.hir_id == site.child_id => Either::Right(Access::Mutated),
            (None, Some((projection, ExprKind::Field(base, _) | ExprKind::Unary(UnOp::Deref, base) | ExprKind::Index(base, ..)))) if base.hir_id == site.child_id => Either::Left(projection),
            (None, _) if is_copy(cx, typeck.expr_ty(current)) => Either::Right(Access::Copied),
            (None, _) => Either::Right(Access::Moved),
        }
    };
    match analyze(expr) {
        Either::Right(result) => result,
        Either::Left(projection) => iter::successors(Some(analyze(projection)), |state| match state {
            Either::Left(next) => Some(analyze(next)),
            Either::Right(_) => None,
        })
        .find_map(|state| match state {
            Either::Left(_) => None,
            Either::Right(Access::Assigned(_) | Access::Mutated) => Some(Access::Mutated),
            Either::Right(Access::Copied | Access::Borrowed) => Some(Access::Borrowed),
            Either::Right(Access::Moved) => Some(Access::Moved),
        })
        .unwrap_or(Access::Moved),
    }
}

pub(crate) fn accessed_field(typeck: &TypeckResults<'_>, access: &Expr<'_>) -> Option<DefId> {
    match access.kind {
        ExprKind::Field(base, _) => Some(typeck.expr_ty_adjusted(base).peel_refs().ty_adt_def()?.non_enum_variant().fields[typeck.field_index(access.hir_id)].did),
        _ => None,
    }
}

pub(crate) fn place(cx: &LateContext<'_>, expr: &Expr<'_>) -> Option<Place> {
    match expr.kind {
        ExprKind::Field(..) => accessed_field(cx.typeck_results(), expr)?.as_local().map(Place::Field),
        ExprKind::Path(qpath) => match cx.qpath_res(&qpath, expr.hir_id) {
            Res::Local(binding) => Some(if matches!(cx.tcx.parent_hir_node(binding), Node::Param(_)) { Place::Parameter(binding) } else { Place::Local(binding) }),
            res => res.opt_def_id().filter(|&item| cx.tcx.is_static(item))?.as_local().map(Place::Static),
        },
        _ => None,
    }
}

// --- [PATTERNS]

pub(crate) fn alternatives<'tcx>(pat: &'tcx Pat<'tcx>) -> Vec<&'tcx Pat<'tcx>> {
    match pat.kind {
        PatKind::Or(nested) => nested.iter().flat_map(alternatives).collect(),
        _ => vec![pat],
    }
}

pub(crate) fn pattern_fields<'tcx>(typeck: &TypeckResults<'tcx>, pat: &'tcx Pat<'tcx>) -> impl Iterator<Item = (DefId, &'tcx Pat<'tcx>)> {
    let variant = |qpath| typeck.pat_ty(pat).ty_adt_def().map(|adt| adt.variant_of_res(typeck.qpath_res(qpath, pat.hir_id)));
    match &pat.kind {
        PatKind::Struct(qpath, fields, _) => variant(qpath).map(|variant| Either::Left(fields.iter().map(move |field| (variant.fields[typeck.field_index(field.hir_id)].did, field.pat)))),
        PatKind::TupleStruct(qpath, fields, rest) => variant(qpath)
            .map(|variant| Either::Right(fields.iter().enumerate_and_adjust(variant.fields.len(), *rest).map(move |(index, field)| (variant.fields[FieldIdx::from_usize(index)].did, field)))),
        _ => None,
    }
    .into_iter()
    .flatten()
}

pub(crate) fn pattern_variant(tcx: TyCtxt<'_>, typeck: &TypeckResults<'_>, pat: &Pat<'_>) -> Option<DefId> {
    let selected = match pat.kind {
        PatKind::Struct(qpath, ..) | PatKind::TupleStruct(qpath, ..) => typeck.qpath_res(&qpath, pat.hir_id),
        _ => pat.res(typeck),
    };
    match selected {
        Res::Def(DefKind::Variant, variant) => Some(variant),
        _ => selected.ctor_parent(&tcx),
    }
}

// --- [TEMPORARIES]

pub(crate) fn has_temporary_drop<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> bool {
    let mut drops = TemporaryDrops { cx, found: false };
    ExprUseVisitor::for_clippy(cx, expr.hir_id.owner.def_id, &mut drops).walk_expr(expr).into_ok();
    drops.found
}
