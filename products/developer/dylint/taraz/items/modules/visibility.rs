use core::ops::ControlFlow;
use core::{iter, mem};

use clippy_utils::res::MaybeDef;
use itertools::Either;
use rustc_hir::def::DefKind;
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{BodyId, Expr, ExprKind, HirId, Node, Pat, Path};
use rustc_middle::hir::nested_filter;
use rustc_middle::ty::{GenericArg, Ty, TyCtxt, TypeckResults};

use crate::bodies::constructed;
use crate::places::{accessed_field, pattern_fields};
use crate::types::signature;

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Reach<'tcx> {
    tcx: TyCtxt<'tcx>,
    typeck: &'tcx TypeckResults<'tcx>,
    module: DefId,
}

impl<'tcx> Reach<'tcx> {
    pub(crate) fn movable(tcx: TyCtxt<'tcx>, target: LocalDefId, module: DefId) -> bool {
        let home = tcx.parent_module_from_def_id(target);
        let held = match tcx.def_kind(target) {
            DefKind::Fn | DefKind::AssocFn => Either::Left(signature(tcx, target.to_def_id()).inputs_and_output.iter()),
            _ => Either::Right(iter::once(tcx.type_of(target).instantiate_identity().skip_normalization())),
        };
        let mut reach = Self { tcx, typeck: tcx.typeck(target), module };
        !held.flat_map(Ty::walk).filter_map(GenericArg::as_type).filter_map(Ty::ty_adt_def).filter_map(|adt| adt.did().as_local()).any(|adt| tcx.parent_module_from_def_id(adt) == home)
            && match tcx.hir_node_by_def_id(target) {
                Node::Item(item) => reach.visit_item(item),
                Node::ImplItem(item) => reach.visit_impl_item(item),
                _ => ControlFlow::Continue(()),
            }
            .is_continue()
    }

    fn read(&self, item: DefId) -> ControlFlow<()> {
        match item.as_local() {
            Some(local)
                if !matches!(
                    self.tcx.def_kind(local),
                    DefKind::TyParam | DefKind::ConstParam | DefKind::LifetimeParam | DefKind::OpaqueTy | DefKind::AnonConst | DefKind::Closure | DefKind::Impl { .. }
                ) && !self.tcx.visibility(local).is_accessible_from(self.module, self.tcx) =>
                ControlFlow::Break(()),
            _ => ControlFlow::Continue(()),
        }
    }
}

impl<'tcx> Visitor<'tcx> for Reach<'tcx> {
    type NestedFilter = nested_filter::OnlyBodies;
    type Result = ControlFlow<()>;

    fn maybe_tcx(&mut self) -> TyCtxt<'tcx> { self.tcx }

    fn visit_nested_body(&mut self, id: BodyId) -> Self::Result {
        let enclosing = mem::replace(&mut self.typeck, self.tcx.typeck_body(id));
        let reached = self.visit_body(self.tcx.hir_body(id));
        self.typeck = enclosing;
        reached
    }

    fn visit_path(&mut self, path: &Path<'tcx>, _: HirId) -> Self::Result {
        path.segments.iter().map(|segment| segment.res).chain([path.res]).filter_map(MaybeDef::opt_def_id).try_for_each(|item| self.read(item))?;
        intravisit::walk_path(self, path)
    }

    fn visit_expr(&mut self, ex: &'tcx Expr<'tcx>) -> Self::Result {
        let typeck = self.typeck;
        let items = match ex.kind {
            ExprKind::MethodCall(..) => Either::Left(typeck.type_dependent_def_id(ex.hir_id).into_iter()),
            ExprKind::Field(..) => Either::Left(accessed_field(typeck, ex).into_iter()),
            _ => Either::Right(constructed(typeck, ex).into_iter().flat_map(|(_, fields)| fields).map(|(field, _)| field.did)),
        };
        items.into_iter().try_for_each(|item| self.read(item))?;
        intravisit::walk_expr(self, ex)
    }

    fn visit_pat(&mut self, p: &'tcx Pat<'tcx>) -> Self::Result {
        pattern_fields(self.typeck, p).try_for_each(|(field, _)| self.read(field))?;
        intravisit::walk_pat(self, p)
    }
}
