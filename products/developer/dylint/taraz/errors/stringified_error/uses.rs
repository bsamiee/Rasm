use core::ops::Range;

use clippy_utils::res::MaybeResPath as _;
use rustc_data_structures::fx::FxHashMap;
use rustc_hir::def_id::LocalDefId;
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{Expr, ExprKind, HirId, HirIdMap, Node};
use rustc_hir_typeck::expr_use_visitor::{Delegate, ExprUseVisitor, PlaceBase, PlaceWithHirId};
use rustc_lint::LateContext;
use rustc_middle::hir::nested_filter;
use rustc_middle::mir::FakeReadCause;
use rustc_middle::ty::{self, TyCtxt, UpvarId, UpvarPath};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Uses<'tcx> {
    tcx: TyCtxt<'tcx>,
    ends: FxHashMap<HirId, usize>,
    reads: FxHashMap<HirId, Vec<(usize, &'tcx Expr<'tcx>)>>,
    position: usize,
    mutations: FxHashMap<LocalDefId, Mutations>,
}

impl<'tcx> Uses<'tcx> {
    pub(super) fn new(tcx: TyCtxt<'tcx>, root: LocalDefId) -> Self {
        let mut uses = Self { tcx, ends: FxHashMap::default(), reads: FxHashMap::default(), position: 0, mutations: FxHashMap::default() };
        uses.visit_expr(tcx.hir_body_owned_by(root).value);
        uses
    }

    pub(super) fn after(&mut self, cx: &LateContext<'tcx>, binding: HirId, written: HirId) -> Range<usize> {
        let owner = cx.tcx.hir_enclosing_body_owner(binding);
        let mutations = self.mutations.entry(owner).or_insert_with(|| {
            let mut mutations = Mutations::default();
            ExprUseVisitor::for_clippy(cx, owner, &mut mutations).walk_expr(cx.tcx.hir_body_owned_by(owner).value).into_ok();
            mutations
        });
        let reads = self.reads.get(&binding).map_or(&[][..], Vec::as_slice);
        let end = self.ends[&written];
        let start = reads.partition_point(|&(position, _)| position < end);
        let repeating = |(scope, node)| matches!(node, Node::Expr(Expr { kind: ExprKind::Loop(..), .. })) && !cx.tcx.hir_parent_id_iter(binding).any(|parent| parent == scope);
        let stop = match mutations.0.get(&binding) {
            Some(sites) if !cx.tcx.hir_parent_iter(written).any(repeating) => sites
                .iter()
                .filter_map(|mutation| self.ends.get(mutation))
                .copied()
                .filter(|&position| position > end)
                .min()
                .map_or(reads.len(), |stop| reads.partition_point(|&(position, _)| position < stop)),
            Some(_) => start,
            None => reads.len(),
        };
        start..stop
    }

    pub(super) fn read(&self, binding: HirId, index: usize) -> &'tcx Expr<'tcx> { self.reads[&binding][index].1 }
}

impl<'tcx> Visitor<'tcx> for Uses<'tcx> {
    type NestedFilter = nested_filter::OnlyBodies;

    fn maybe_tcx(&mut self) -> Self::MaybeTyCtxt { self.tcx }

    fn visit_expr(&mut self, ex: &'tcx Expr<'tcx>) {
        ex.res_local_id().into_iter().for_each(|local| self.reads.entry(local).or_default().push((self.position, ex)));
        self.position += 1;
        intravisit::walk_expr(self, ex);
        self.ends.insert(ex.hir_id, self.position);
    }
}

#[derive(Default)]
struct Mutations(HirIdMap<Vec<HirId>>);

impl<'tcx> Delegate<'tcx> for Mutations {
    fn consume(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn use_cloned(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn borrow(&mut self, place_with_id: &PlaceWithHirId<'tcx>, diag_expr_id: HirId, bk: ty::BorrowKind) { _ = matches!(bk, ty::BorrowKind::Mutable).then(|| self.mutate(place_with_id, diag_expr_id)); }

    fn mutate(&mut self, assignee_place: &PlaceWithHirId<'tcx>, diag_expr_id: HirId) {
        match assignee_place.place.base {
            PlaceBase::Local(binding) | PlaceBase::Upvar(UpvarId { var_path: UpvarPath { hir_id: binding }, .. }) => Some(binding),
            PlaceBase::Rvalue | PlaceBase::StaticItem => None,
        }
        .into_iter()
        .for_each(|binding| self.0.entry(binding).or_default().push(diag_expr_id));
    }

    fn bind(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn fake_read(&mut self, _: &PlaceWithHirId<'tcx>, _: FakeReadCause, _: HirId) {}
}
