use clippy_utils::macros::{FormatArgsStorage, find_format_arg_expr, first_node_in_macro, matching_root_macro_call, root_macro_call_first_node};
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::sugg::Sugg;
use clippy_utils::{fn_def_id, get_parent_expr, sym};
use rustc_ast::{FormatArgsPiece, FormatOptions, FormatTrait};
use rustc_attr_ir::lang_items::LangItem;
use rustc_errors::Applicability;
use rustc_hir::def_id::LocalDefIdMap;
use rustc_hir::{Body, Expr, ExprKind, HirId, Node, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass, std_or_core};
use rustc_middle::ty::{AdtDef, TyCtxt};
use rustc_span::Span;

use super::has_temporary_drop;
use crate::{Renderings, Shared, associated_trait, emit, expanded_externally, impl_owner, suggest};

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|_, shared| Pass {
    format_args: FormatArgsStorage = shared.format_args.clone(),
    renderings: Renderings = shared.renderings.clone(),
    pending: LocalDefIdMap<Vec<(HirId, Span, Option<(String, Applicability)>)>> = LocalDefIdMap::default(),
};
    DISPLAY_FORMAT: "`format!` wrapping one non-text `Display` value without formatting options",
    LITERAL_WRITE: "writing a literal through `Formatter::write_fmt` in place of `Formatter::write_str`",
);

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let enum_self_match = |source| {
            let owner = cx.tcx.hir_enclosing_body_owner(source);
            if let Some(implementation) = cx.tcx.inherent_impl_of_assoc(owner.to_def_id())
                && cx.tcx.associated_item(owner.to_def_id()).is_method()
                && cx.tcx.type_of(implementation).instantiate_identity().skip_normalization().ty_adt_def().is_some_and(AdtDef::is_enum)
                && let body = cx.tcx.hir_body_owned_by(owner)
                && let [receiver, ..] = body.params
                && let PatKind::Binding(_, binding, _, _) = receiver.pat.kind
            {
                cx.tcx.hir_parent_iter(source).any(|(_, node)| match node {
                    Node::Expr(Expr { kind: ExprKind::Match(value, _, _), .. }) =>
                        (match value.kind {
                            ExprKind::Unary(UnOp::Deref, inner) => inner,
                            _ => value,
                        })
                        .res_local_id()
                            == Some(binding),
                    _ => false,
                })
            } else {
                false
            }
        };

        let display = || {
            let parent = first_node_in_macro(cx, expr)?;
            let call = matching_root_macro_call(cx, expr.span, sym::format_macro).filter(|call| parent != call.expn && !expanded_externally(cx, call.span))?;
            let args = self.format_args.get(cx, expr, call.expn)?;
            match (args.arguments.all_args(), &args.template) {
                ([argument], [FormatArgsPiece::Placeholder(placeholder)]) if placeholder.format_trait == FormatTrait::Display && placeholder.format_options == FormatOptions::default() => {
                    let value = find_format_arg_expr(expr, argument)?;
                    let held = cx.typeck_results().expr_ty(value).peel_refs();
                    (!held.is_str() && !held.is_lang_item(cx, LangItem::String)).then_some(())?;
                    let borrowed = get_parent_expr(cx, value)?;
                    (matches!(borrowed.kind, ExprKind::AddrOf(..)) && !has_temporary_drop(cx, borrowed)).then(|| {
                        let mut applicability = Applicability::MachineApplicable;
                        let shadowed = held.opt_def_id().is_some_and(|owner| {
                            cx.tcx.inherent_impls(owner).iter().any(|implementation| cx.tcx.associated_items(*implementation).filter_by_name_unhygienic(sym::to_string).next().is_some())
                        });
                        let written = Sugg::hir_with_context(cx, value, call.span.ctxt(), "..", &mut applicability).maybe_paren();
                        (call.span, (!shadowed && std_or_core(cx) == Some("std")).then(|| (format!("{written}.to_string()"), applicability)))
                    })
                }
                _ => None,
            }
        };
        display().into_iter().for_each(|(span, rewrite)| {
            let owner = cx.tcx.typeck_root_def_id_local(cx.tcx.hir_enclosing_body_owner(expr.hir_id));
            self.pending.entry(owner).or_default().push((expr.hir_id, span, rewrite));
        });

        if let ExprKind::MethodCall(_, receiver, [_], _) = expr.kind
            && let Some(call) = root_macro_call_first_node(cx, expr)
            && matches!(cx.tcx.get_diagnostic_name(call.def_id), Some(sym::write_macro | sym::writeln_macro))
            && !expanded_externally(cx, call.span)
            && !associated_trait(cx.tcx, cx.tcx.hir_enclosing_body_owner(expr.hir_id).to_def_id()).is_diag_item(cx, sym::Display)
            && !enum_self_match(expr.hir_id)
            && cx.typeck_results().expr_ty(receiver).peel_refs().is_diag_item(cx, sym::Formatter)
            && fn_def_id(cx, expr).is_some_and(|method| cx.tcx.item_name(method) == sym::write_fmt && impl_owner(cx.tcx, method).is_diag_item(cx, sym::Formatter))
            && let Some(args) = self.format_args.get(cx, expr, call.expn)
            && args.arguments.all_args().is_empty()
        {
            let text: String = args
                .template
                .iter()
                .filter_map(|piece| match piece {
                    FormatArgsPiece::Literal(text) => Some(text.as_str()),
                    FormatArgsPiece::Placeholder(_) => None,
                })
                .collect();
            emit(cx, LITERAL_WRITE, expr.hir_id, call.span, "formatter writes a literal through formatting arguments", |diag| {
                let mut applicability = Applicability::MachineApplicable;
                let receiver = Sugg::hir_with_context(cx, receiver, call.span.ctxt(), "formatter", &mut applicability);
                suggest(cx, expr.hir_id, diag, call.span, "write the literal directly", format!("{}.write_str({text:?})", receiver.maybe_paren()), applicability);
            });
        }
    }

    fn check_body_post(&mut self, cx: &LateContext<'tcx>, body: &Body<'tcx>) {
        let owner = cx.tcx.hir_body_owner_def_id(body.id());
        if cx.tcx.typeck_root_def_id_local(owner) == owner {
            let reported = self.renderings.take(owner);
            self.pending.remove(&owner).into_iter().flatten().filter(|(source, ..)| !reported.contains(source)).for_each(|(source, span, rewrite)| {
                emit(cx, DISPLAY_FORMAT, source, span, "`format!` wraps one `Display` value without formatting options", |diag| {
                    let help = "call the `ToString::to_string` trait method on the formatted value";
                    match rewrite {
                        Some((written, applicability)) => suggest(cx, source, diag, span, help, written, applicability),
                        None => _ = diag.help(help),
                    }
                });
            });
        }
    }
}
