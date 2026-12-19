use core::iter;
use core::ops::ControlFlow;

use clippy_utils::res::MaybeResPath as _;
use clippy_utils::source::snippet;
use clippy_utils::ty::{is_copy, peel_and_count_ty_refs};
use clippy_utils::{get_parent_expr, peel_blocks};
use itertools::Itertools as _;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::intravisit::{FnKind, Visitor, walk_pat};
use rustc_hir::{BindingMode, Body, ByRef, Expr, ExprKind, FnDecl, Mutability, Node, Pat, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty;
use rustc_middle::ty::adjustment::{Adjust, Adjustment, DerefAdjustKind};
use rustc_span::Span;
use rustc_span::def_id::LocalDefId;

use crate::origins::expanded_externally;
use crate::report::emit;

// --- [MODELS] --------------------------------------------------------------------------

struct Parameters<'cx, 'tcx> {
    cx: &'cx LateContext<'tcx>,
    body: &'tcx Body<'tcx>,
}

// --- [SERVICES] ------------------------------------------------------------------------

lint!(UNDESTRUCTURED_CLOSURE_PARAMETER: "closure parameters read only through dereferences, or by each of their tuple fields, which a reference or tuple pattern destructures");

// --- [OPERATIONS] ----------------------------------------------------------------------

fn uses<'tcx>(cx: &LateContext<'tcx>, within: &'tcx Pat<'tcx>) -> impl Iterator<Item = &'tcx Expr<'tcx>> {
    let tcx = cx.tcx;
    tcx.hir_owner_nodes(within.hir_id.owner)
        .nodes
        .iter()
        .filter_map(|parented| match parented.node {
            Node::Expr(expr) => Some(expr),
            _ => None,
        })
        .filter(move |expr| expr.res_local_id().is_some_and(|local| iter::once(local).chain(tcx.hir_parent_id_iter(local)).contains(&within.hir_id)))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> Visitor<'tcx> for Parameters<'_, 'tcx> {
    type Result = ControlFlow<(Span, &'static str, String)>;

    fn visit_pat(&mut self, p: &'tcx Pat<'tcx>) -> Self::Result {
        let cx = self.cx;
        let typeck = cx.typeck_results();
        let held = typeck.pat_adjustments().get(p.hir_id).and_then(|adjustments| adjustments.first()).map_or_else(|| typeck.node_type(p.hir_id), |adjustment| adjustment.source);
        let (referent, references, _) = peel_and_count_ty_refs(held);
        let implicit = matches!(p.kind, PatKind::Binding(BindingMode(ByRef::No, _), ..)) && typeck.pat_binding_modes().get(p.hir_id).is_some_and(|&BindingMode(by, _)| matches!(by, ByRef::Yes(..)));
        let shared = !iter::successors(Some(held), |layer| match *layer.kind() {
            ty::Ref(_, inner, _) => Some(inner),
            _ => None,
        })
        .any(|layer| matches!(layer.kind(), ty::Ref(_, _, Mutability::Mut)));
        let fields = match (referent.kind(), p.kind) {
            (ty::Tuple(elements), PatKind::Binding(BindingMode(ByRef::No, _), _, ident, None)) if shared => uses(cx, p)
                .map(|read| match cx.tcx.parent_hir_node(read.hir_id) {
                    Node::Expr(field @ Expr { kind: ExprKind::Field(..), .. }) => Some(typeck.field_index(field.hir_id).index()),
                    _ => None,
                })
                .collect::<Option<FxHashSet<_>>>()
                .filter(|read| read.len() == elements.len())
                .map(|_| (elements.len(), ident)),
            _ => None,
        };
        let reads = uses(cx, p)
            .filter_map(|read| {
                iter::successors(Some(read), |expr| {
                    get_parent_expr(cx, expr).filter(|parent| {
                        matches!(parent.kind, ExprKind::Unary(UnOp::Deref, _)) && !typeck.is_method_call(parent) && typeck.expr_ty(expr).is_ref() && is_copy(cx, typeck.expr_ty(parent))
                    })
                })
                .enumerate()
                .last()
            })
            .map(|(explicit, outermost)| {
                let adjustments = typeck.expr_adjustments(outermost);
                let copied = iter::zip(iter::once(typeck.expr_ty(outermost)).chain(adjustments.iter().map(|adjustment| adjustment.target)), adjustments)
                    .take_while(|&(source, adjustment)| source.is_ref() && matches!(adjustment.kind, Adjust::Deref(DerefAdjustKind::Builtin)) && is_copy(cx, adjustment.target))
                    .count();
                (explicit + copied - usize::from(copied > 0 && matches!(adjustments.get(copied), Some(Adjustment { kind: Adjust::Borrow(_), .. }))), explicit > 0)
            })
            .reduce(|(left, seen), (right, found)| (left.min(right), seen || found));
        let dereferenced = (shared
            && p.walk_short(|part| !matches!(part.kind, PatKind::Wild | PatKind::Binding(BindingMode(ByRef::Yes(..), _), ..)))
            && !matches!(peel_blocks(self.body.value).kind, ExprKind::Unary(UnOp::Deref, inner) if uses(cx, p).any(|read| read.hir_id == inner.hir_id)))
        .then_some(reads)
        .flatten()
        .filter(|&(depth, explicit)| explicit && depth > 0);
        match (fields, dereferenced) {
            _ if implicit => ControlFlow::Continue(()),
            (Some((count, ident)), _) => ControlFlow::Break((
                p.span,
                "tuple parameter is read only by field",
                format!(
                    "{}({}{})",
                    if is_copy(cx, referent) { "&".repeat(references) } else { String::new() },
                    (0..count).map(|index| format!("{ident}_{index}")).join(", "),
                    if count == 1 { "," } else { "" }
                ),
            )),
            (None, Some((depth, _))) => ControlFlow::Break((p.span, "parameter is read only through dereferences", format!("{}{}", "&".repeat(depth), snippet(cx, p.span, "_")))),
            (None, None) => walk_pat(self, p),
        }
    }
}

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_fn(&mut self, cx: &LateContext<'tcx>, kind: FnKind<'tcx>, _: &'tcx FnDecl<'tcx>, body: &'tcx Body<'tcx>, span: Span, closure: LocalDefId) {
        let mut parameters = Parameters { cx, body };
        (matches!(kind, FnKind::Closure) && !span.from_expansion() && !expanded_externally(cx, span))
            .then(|| body.params.iter().find_map(|parameter| parameters.visit_pat(parameter.pat).break_value()))
            .flatten()
            .into_iter()
            .for_each(|(at, message, pattern)| {
                emit(cx, UNDESTRUCTURED_CLOSURE_PARAMETER, cx.tcx.local_def_id_to_hir_id(closure), at, message, |diag| {
                    diag.span_help(at, format!("destructure it as `{pattern}` and read the bound values"));
                });
            });
    }
}
