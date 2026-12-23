use clippy_utils::macros::{FormatArgsStorage, root_macro_call_first_node};
use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::{expr_or_init, fn_def_id, sym};
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::Ty;

use crate::bodies::constructed;
use crate::definitions::{associated_trait, paths};
use crate::origins::expanded_externally;
use crate::places::{Access, Place, access, place};
use crate::renderings::{Renderings, displayed};
use crate::report::emit;
use crate::types::is_text;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, shared| Pass {
    identifiers: FxHashSet<DefId> = paths(tcx, PathNS::Type, &["uuid::Uuid", "uuid::fmt::Hyphenated", "uuid::fmt::Simple", "uuid::fmt::Urn", "uuid::fmt::Braced"]),
    format_args: FormatArgsStorage = shared.format_args.clone(),
    renderings: Renderings = shared.renderings.clone(),
}; STRINGIFIED_UUID: "text fields of local structs set from a `Uuid` rendered to text");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let checked = matches!(expr.kind, ExprKind::Struct(..) | ExprKind::Call(..) | ExprKind::Field(..)) && !expanded_externally(cx, expr.span);
        let identifier = |held: Ty<'_>| held.peel_refs().ty_adt_def().is_some_and(|adt| self.identifiers.contains(&adt.did()));
        let rendered = |value: &'tcx Expr<'tcx>| {
            let value = expr_or_init(cx, value);
            match value.kind {
                _ if let Some(call) = root_macro_call_first_node(cx, value).filter(|call| cx.tcx.is_diagnostic_item(sym::format_macro, call.def_id)) =>
                    displayed(cx, &self.format_args, value, &call).filter(|shown| identifier(typeck.expr_ty(shown))).map(|_| (call.span, value.hir_id)),
                ExprKind::MethodCall(_, receiver, [], _) | ExprKind::Call(_, [receiver])
                    if fn_def_id(cx, value).and_then(|method| associated_trait(cx.tcx, method)).is_diag_item(cx, sym::ToString) && identifier(typeck.expr_ty(receiver)) =>
                    Some((value.span, value.hir_id)),
                _ => None,
            }
        };

        let built = constructed(typeck, expr)
            .filter(|_| checked)
            .into_iter()
            .flat_map(|(_, fields)| fields)
            .filter(|(field, _)| field.did.is_local() && is_text(cx, cx.tcx.type_of(field.did).instantiate_identity().skip_normalization()))
            .map(|(field, value)| (field.name, value));
        let assigned = match checked.then(|| (place(cx, expr), access(cx, expr))) {
            Some((Some(Place::Field(field)), Access::Assigned(value))) => Some((cx.tcx.item_name(field), value)),
            Some(
                (Some(Place::Field(_)), Access::Copied | Access::Borrowed | Access::Moved | Access::Mutated)
                | (Some(Place::Static(_) | Place::Local(_) | Place::Parameter(_)) | None, Access::Copied | Access::Borrowed | Access::Moved | Access::Mutated | Access::Assigned(_)),
            )
            | None => None,
        };

        built.chain(assigned).filter_map(|(field, value)| Some((field, rendered(value)?))).for_each(|(field, (span, origin))| {
            emit(cx, STRINGIFIED_UUID, expr.hir_id, span, format!("field `{field}` holds a `Uuid` rendered to text"), |diag| {
                self.renderings.record(cx, origin);
                diag.help(format!("declare `{field}` as `newtype_uuid::TypedUuid<K>` for an entity identifier, or as `uuid::Uuid`"));
            });
        });
    }
}
