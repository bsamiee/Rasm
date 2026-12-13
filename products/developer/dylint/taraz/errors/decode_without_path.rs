use clippy_utils::paths::PathNS;
use clippy_utils::{fn_def_id, sym};
use rustc_ast::tokenstream::TokenTree;
use rustc_attr_ir::{AttrArgs, Attribute, HasAttrs as _};
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def::CtorKind;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, Mutability};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{TyCtxt, TypeVisitableExt as _};
use rustc_span::Symbol;

use crate::{emit, expanded_externally, is_text, paths, result_parts};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    deserialize: FxHashSet<DefId>,
    value: FxHashSet<DefId>,
    tracked: FxHashSet<DefId>,
    tracked_read: FxHashSet<DefId>,
    track: FxHashSet<DefId>,
    json: FxHashSet<DefId>,
    str_deserializers: FxHashSet<DefId>,
    deserialize_derive: FxHashSet<DefId>,
}

lint!(Pass;
    DECODE_WITHOUT_PATH: "`Deserialize::deserialize` calls on concrete untracked deserializers, except primitives, text, `serde_json::Value`, or derived unit enums decoded by `StrDeserializer`",
    TRAILING_JSON: "One-shot JSON deserialization that drops its deserializer without consuming the input",
);

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>) -> Self {
        Self {
            deserialize: paths(tcx, PathNS::Value, &["serde::de::Deserialize::deserialize", "serde_core::de::Deserialize::deserialize"]),
            value: paths(tcx, PathNS::Type, &["serde_json::value::Value"]),
            tracked: paths(tcx, PathNS::Type, &["serde_path_to_error::Deserializer"]),
            tracked_read: paths(tcx, PathNS::Value, &["serde_path_to_error::deserialize"]),
            track: paths(tcx, PathNS::Value, &["serde_path_to_error::Deserializer::new"]),
            json: paths(tcx, PathNS::Value, &["serde_json::Deserializer::from_str", "serde_json::Deserializer::from_slice"]),
            str_deserializers: paths(tcx, PathNS::Type, &["serde::de::value::StrDeserializer"]),
            deserialize_derive: paths(tcx, PathNS::Macro, &["serde::Deserialize"]),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let ExprKind::Call(callee, [deserializer]) = expr.kind else { return };
        let Some(called) = fn_def_id(cx, expr) else { return };
        let ordinary = cx.tcx.opt_associated_item(called).and_then(|item| item.trait_item_or_self().ok()).filter(|item| self.deserialize.contains(item));
        if (ordinary.is_none() && !self.tracked_read.contains(&called)) || expanded_externally(cx, expr.span) {
            return;
        }
        let input = match deserializer.kind {
            ExprKind::Call(_, [input, _]) if fn_def_id(cx, deserializer).is_some_and(|called| self.track.contains(&called)) => input,
            _ => deserializer,
        };
        if let ExprKind::AddrOf(_, Mutability::Mut, fresh) = input.kind
            && let ExprKind::Call(..) = fresh.kind
            && fn_def_id(cx, fresh).is_some_and(|called| self.json.contains(&called))
        {
            emit(cx, TRAILING_JSON, expr.hir_id, fresh.span, "JSON input can contain trailing data after the decoded value", |diag| {
                diag.help("keep the deserializer and call `Deserializer::end()` after successful decoding, or use a stream deserializer to read successive values");
            });
        }
        let delegated = |owner: DefId, keys: &[Symbol]| {
            owner
                .get_attrs(&cx.tcx)
                .iter()
                .filter_map(|attribute| match attribute {
                    Attribute::DeriveHelper(helper)
                        if helper.path.segments.iter().eq([&sym::serde])
                            && let AttrArgs::Delimited(arguments) = &helper.args =>
                        Some(&arguments.tokens),
                    _ => None,
                })
                .flat_map(|tokens| tokens.iter())
                .any(|tree| matches!(tree, TokenTree::Token(token, _) if keys.iter().any(|&key| token.is_ident_named(key))))
        };
        if let Some(called) = ordinary
            && let typeck = cx.typeck_results()
            && let source = typeck.expr_ty(deserializer)
            && !source.has_param()
            && let source_adt = source.peel_refs().ty_adt_def()
            && source_adt.is_none_or(|held| !self.tracked.contains(&held.did()))
            && result_parts(cx, typeck.expr_ty(expr)).is_some_and(|(decoded, _)| {
                let target = decoded.peel_refs();
                !target.is_primitive()
                    && !is_text(cx, target)
                    && target.ty_adt_def().is_none_or(|held| {
                        !(self.value.contains(&held.did())
                            || source_adt.is_some_and(|adt| self.str_deserializers.contains(&adt.did()))
                                && held.is_enum()
                                && !delegated(held.did(), &[sym::from, sym::try_from])
                                && held
                                    .variants()
                                    .iter()
                                    .all(|variant| variant.ctor_kind() == Some(CtorKind::Const) && !delegated(variant.def_id, &[Symbol::intern("with"), Symbol::intern("deserialize_with")]))
                                && cx
                                    .tcx
                                    .non_blanket_impls_for_ty(cx.tcx.parent(called), decoded)
                                    .filter(|&implementation| cx.tcx.is_automatically_derived(implementation))
                                    .any(|implementation| cx.tcx.expn_that_defined(implementation).expn_data().macro_def_id.is_some_and(|derived| self.deserialize_derive.contains(&derived))))
                    })
            })
        {
            let source = with_forced_trimmed_paths!(source.to_string());
            emit(cx, DECODE_WITHOUT_PATH, expr.hir_id, callee.span, format!("`Deserialize::deserialize` decodes `{source}` without tracking the field path"), |diag| {
                diag.help("decode through `serde_path_to_error::deserialize`");
            });
        }
    }
}
