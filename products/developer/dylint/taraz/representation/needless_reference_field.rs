use core::mem;

use clippy_utils::res::MaybeDef as _;
use clippy_utils::{get_parent_expr, sym};
use rustc_data_structures::fx::{FxHashMap, FxIndexMap};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::Visitor;
use rustc_hir::{Expr, ExprKind, HirId, ItemKind, Lifetime, LifetimeKind, Mutability, Node, Pat, TyKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_span::Span;

use crate::origins::{derived_impl, expanded_externally, exported};
use crate::places::{Access, access, accessed_field, pattern_fields};
use crate::report::emit;

// --- [TYPES] ---------------------------------------------------------------------------

struct LifetimeUses {
    single: FxHashMap<LocalDefId, Option<HirId>>,
}

impl<'tcx> Visitor<'tcx> for LifetimeUses {
    fn visit_lifetime(&mut self, lifetime: &'tcx Lifetime) {
        if let LifetimeKind::Param(param) = lifetime.kind {
            self.single.entry(param).and_modify(|single| *single = None).or_insert(Some(lifetime.hir_id));
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|_, _| Pass {
    fields: FxIndexMap<LocalDefId, Option<(DefId, Vec<Span>)>>,
}; NEEDLESS_REFERENCE_FIELD: "shared reference fields read only to copy one field of their referent");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        if let ExprKind::Field(_, ident) = expr.kind
            && matches!(typeck.expr_ty(expr).kind(), ty::Ref(_, _, Mutability::Not))
            && let Some(field) = accessed_field(typeck, expr).and_then(DefId::as_local)
            && !cx
                .tcx
                .trait_impl_of_assoc(cx.tcx.typeck_root_def_id(cx.tcx.hir_enclosing_body_owner(expr.hir_id).to_def_id()))
                .is_some_and(|implementation| derived_impl(cx.tcx, implementation) && matches!(cx.tcx.impl_trait_id(implementation).opt_diag_name(cx), Some(sym::Debug | sym::Clone)))
        {
            let read = get_parent_expr(cx, expr).and_then(|parent| match (parent.kind, access(cx, parent)) {
                (ExprKind::Field(_, subfield), Access::Copied) => Some((accessed_field(typeck, parent)?, ident.span.to(subfield.span))),
                (_, Access::Copied | Access::Borrowed | Access::Moved | Access::Mutated | Access::Assigned(_)) => None,
            });
            let used = self.fields.entry(field).or_insert_with(|| read.map(|(subfield, _)| (subfield, Vec::new())));
            match (used.as_mut(), read) {
                (Some((subfield, reads)), Some((read, span))) if *subfield == read => reads.push(span),
                _ => *used = None,
            }
        }
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        self.fields.extend(cx.typeck_results.into_iter().flat_map(|typeck| pattern_fields(typeck, pat)).filter_map(|(field, _)| Some((field.as_local()?, None))));
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let mut lifetimes = FxHashMap::<LocalDefId, FxHashMap<LocalDefId, Option<HirId>>>::default();
        mem::take(&mut self.fields)
            .into_iter()
            .filter_map(|(field, used)| {
                let (subfield, reads) = used?;
                let item = cx.tcx.hir_expect_item(cx.tcx.local_parent(field));
                if let ItemKind::Struct(ident, ..) = item.kind
                    && let Node::Field(field_def) = cx.tcx.hir_node_by_def_id(field)
                    && let representation = cx.tcx.adt_def(item.owner_id).repr()
                    && !expanded_externally(cx, field_def.span)
                    && !exported(cx, field)
                    && representation.rust()
                    && !representation.packed()
                    && representation.align.is_none()
                    && let TyKind::Ref(lifetime, _, Mutability::Not) = field_def.ty.kind
                    && let reference = cx.tcx.type_of(field).instantiate_identity().skip_normalization()
                    && let ty::Adt(owner, args) = reference.peel_refs().kind()
                    && cx.tcx.parent(subfield) == owner.did()
                    && let ty = cx.tcx.type_of(subfield).instantiate(cx.tcx, args).skip_normalization()
                    && let typing_env = ty::TypingEnv::non_body_analysis(cx.tcx, item.owner_id)
                    && let [Ok(value), Ok(pointer)] = [ty, reference].map(|measured| cx.tcx.layout_of(typing_env.as_query_input(measured)))
                    && value.size <= pointer.size
                    && value.align <= pointer.align
                {
                    Some((item, ident, field_def, lifetime, ty, subfield, reads))
                } else {
                    None
                }
            })
            .for_each(|(item, ident, field_def, lifetime, ty, subfield, reads)| {
                let (field_name, name) = (field_def.ident, cx.tcx.item_name(subfield));
                let removal = if let LifetimeKind::Param(param) = lifetime.kind
                    && lifetimes
                        .entry(item.owner_id.def_id)
                        .or_insert_with(|| {
                            let mut uses = LifetimeUses { single: FxHashMap::default() };
                            uses.visit_item(item);
                            uses.single
                        })
                        .get(&param)
                        == Some(&Some(lifetime.hir_id))
                {
                    format!(" and remove `{lifetime}`")
                } else {
                    String::new()
                };
                emit(cx, NEEDLESS_REFERENCE_FIELD, field_def.hir_id, field_def.span, format!("`{ident}` holds `{field_name}` by reference only to copy `{field_name}.{name}`"), |diag| {
                    diag.span_note(reads, format!("`{field_name}.{name}` copied here")).help(format!("store the `{ty}` of `{field_name}.{name}` in place of `{field_name}`{removal}"));
                });
            });
    }
}
