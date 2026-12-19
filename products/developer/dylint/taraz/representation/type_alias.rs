use core::ops::ControlFlow;

use clippy_utils::source::snippet_opt;
use clippy_utils::ty::is_copy;
use clippy_utils::visitors::for_each_local_use_after_expr;
use rustc_hir::def::{DefKind, Res};
use rustc_hir::{BindingMode, Expr, ExprKind, GenericBound, HirId, ImplItem, ImplItemKind, Item, ItemKind, LetStmt, Node, OpaqueTyOrigin, Pat, PatKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{self, GenericArg};
use rustc_span::{Ident, Span};

use crate::origins::{expanded_externally, workspace_def};
use crate::places::{Access, access};
use crate::report::emit;

// --- [SERVICES] ------------------------------------------------------------------------

lint!(
    TYPE_ALIAS: "free and inherent associated aliases that rename an existing type, and trait aliases that rename one bound",
    VALUE_ALIAS: "a binding that only copies an immutable value under a second name"
);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn report_type_alias(cx: &LateContext<'_>, node: HirId, span: Span, alias: Ident, bound: Option<&GenericBound<'_>>) {
    let tcx = cx.tcx;
    let owner = node.owner;
    if !expanded_externally(cx, span)
        && (span.contains(alias.span) && span != alias.span || tcx.expn_that_defined(owner).expn_data().macro_def_id.is_none_or(|defined| workspace_def(cx, defined)))
        && let Some(target) = bound.map_or_else(
            || {
                let held = tcx.type_of(owner).instantiate_identity().skip_normalization();
                let defines_opaque = held
                    .walk()
                    .filter_map(GenericArg::as_type)
                    .filter_map(|written| match *written.kind() {
                        ty::Alias(_, ty::AliasTy { kind: ty::Opaque { def_id }, .. }) => def_id.as_local(),
                        _ => None,
                    })
                    .any(|defined| matches!(tcx.local_opaque_ty_origin(defined), OpaqueTyOrigin::TyAlias { parent, .. } if parent == owner.def_id));
                (!defines_opaque).then(|| with_forced_trimmed_paths!(held.to_string()))
            },
            |written| snippet_opt(cx, written.span()),
        )
    {
        emit(cx, TYPE_ALIAS, node, span, format!("`{alias}` renames `{target}`"), |diag| {
            diag.help(format!("write `{target}` at each use and delete `{alias}`"));
        });
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        let tcx = cx.tcx;
        if let LetStmt { pat: &Pat { kind: PatKind::Binding(BindingMode::NONE, binding, alias, None), .. }, ty: None, init: Some(value), .. } = *local
            && let ExprKind::Path(written) = value.kind
            && let Some(origin) = match cx.qpath_res(&written, value.hir_id) {
                Res::Local(id) if matches!(tcx.hir_node(id), Node::Pat(Pat { kind: PatKind::Binding(BindingMode::NONE, _, name, _), .. }) if name.name != alias.name) => snippet_opt(cx, value.span),
                Res::Def(DefKind::Const | DefKind::AssocConst, id) if tcx.generics_of(id).count() == 0 => snippet_opt(cx, value.span),
                Res::Def(DefKind::ConstParam, _) => snippet_opt(cx, value.span),
                _ => None,
            }
            && !expanded_externally(cx, local.span)
            && is_copy(cx, cx.typeck_results().expr_ty(value))
            && for_each_local_use_after_expr(cx, binding, value.hir_id, |read| {
                let copied = matches!(access(cx, read), Access::Copied)
                    && tcx.hir_enclosing_body_owner(read.hir_id) == tcx.hir_enclosing_body_owner(binding)
                    && matches!(
                        tcx.parent_hir_node(read.hir_id),
                        Node::Expr(Expr { kind: ExprKind::Call(..) | ExprKind::MethodCall(..) | ExprKind::Tup(..) | ExprKind::Array(..) | ExprKind::Binary(..) | ExprKind::Unary(..), .. })
                    );
                if copied { ControlFlow::Continue(()) } else { ControlFlow::Break(()) }
            })
            .is_continue()
        {
            emit(cx, VALUE_ALIAS, local.hir_id, alias.span, format!("`{alias}` copies `{origin}` without changing it"), |diag| {
                diag.help(format!("read `{origin}` directly where `{alias}` is used"));
            });
        }
    }

    fn check_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx Item<'tcx>) {
        match item.kind {
            ItemKind::TyAlias(alias, ..) => report_type_alias(cx, item.hir_id(), item.span, alias, None),
            ItemKind::TraitAlias(_, alias, generics, [bound @ (GenericBound::Trait(_) | GenericBound::Outlives(_))]) if generics.predicates.is_empty() =>
                report_type_alias(cx, item.hir_id(), item.span, alias, Some(bound)),
            _ => (),
        }
    }

    fn check_impl_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx ImplItem<'tcx>) {
        if matches!(item.kind, ImplItemKind::Type(_)) && cx.tcx.inherent_impl_of_assoc(item.owner_id.to_def_id()).is_some() {
            report_type_alias(cx, item.hir_id(), item.span, item.ident, None);
        }
    }
}
