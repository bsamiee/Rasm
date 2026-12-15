use core::iter;

use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeResPath as _;
use clippy_utils::visitors::local_used_once;
use clippy_utils::{fn_def_id, get_enclosing_block, sym};
use rustc_ast::tokenstream::TokenTree;
use rustc_attr_ir::{AttrArgs, Attribute, HasAttrs as _};
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def::CtorKind;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, Mutability, Node, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{Ty, TyKind, TypeVisitableExt as _};
use rustc_span::Symbol;

use crate::{emit, expanded_externally, is_text, item_path, paths, pointee, result_parts};

// --- [CONSTANTS] -----------------------------------------------------------------------

const HELP: &str = "decode through `serde_path_to_error::deserialize` over the format's deserializer";

// --- [SERVICES] ------------------------------------------------------------------------

lint!(|tcx, _| Pass {
    deserialize: FxHashSet<DefId> = paths(tcx, PathNS::Value, &["serde::de::Deserialize::deserialize", "serde_core::de::Deserialize::deserialize"]),
    decoders: FxHashSet<DefId> = paths(
        tcx,
        PathNS::Value,
        &[
            "serde_json::from_str",
            "serde_json::from_slice",
            "serde_json::from_reader",
            "serde_json::from_value",
            "serde_urlencoded::from_str",
            "serde_urlencoded::from_bytes",
            "serde_urlencoded::from_reader",
            "rmp_serde::from_slice",
            "rmp_serde::from_read",
            "rmp_serde::from_read_ref",
            "cbor4ii::serde::from_slice",
            "plist::from_bytes",
            "plist::from_file",
            "plist::from_reader",
            "plist::from_reader_ascii",
            "plist::from_reader_xml",
            "plist::from_value",
            "serde_saphyr::from_str",
            "serde_saphyr::from_str_with_options",
            "serde_saphyr::from_slice",
            "serde_saphyr::from_slice_with_options",
            "serde_saphyr::from_reader",
            "serde_saphyr::from_reader_with_options",
        ],
    ),
    documents: FxHashSet<DefId> = paths(
        tcx,
        PathNS::Type,
        &[
            "serde::de::IgnoredAny",
            "serde_core::de::IgnoredAny",
            "serde_json::Value",
            "serde_json::Map",
            "serde_json::value::RawValue",
            "rmpv::Value",
            "cbor4ii::core::Value",
            "plist::Value",
            "plist::Dictionary",
        ],
    ),
    tracked: FxHashSet<DefId> = paths(tcx, PathNS::Type, &["serde_path_to_error::Deserializer"]),
    tracked_read: FxHashSet<DefId> = paths(tcx, PathNS::Value, &["serde_path_to_error::deserialize"]),
    track: FxHashSet<DefId> = paths(tcx, PathNS::Value, &["serde_path_to_error::Deserializer::new"]),
    json: FxHashSet<DefId> = paths(tcx, PathNS::Value, &["serde_json::Deserializer::from_str", "serde_json::Deserializer::from_slice"]),
    str_deserializers: FxHashSet<DefId> = paths(tcx, PathNS::Type, &["serde::de::value::StrDeserializer", "serde_core::de::value::StrDeserializer"]),
    unit_deserializers: FxHashSet<DefId> = paths(tcx, PathNS::Type, &["serde::de::value::UnitDeserializer", "serde_core::de::value::UnitDeserializer"]),
    containers: FxHashSet<DefId> = paths(
        tcx,
        PathNS::Type,
        &["serde::de::value::MapDeserializer", "serde_core::de::value::MapDeserializer", "serde::de::value::SeqDeserializer", "serde_core::de::value::SeqDeserializer"],
    ),
    empty: FxHashSet<DefId> = paths(tcx, PathNS::Type, &["core::iter::Empty"]),
    deserialize_derive: FxHashSet<DefId> = paths(tcx, PathNS::Macro, &["serde::Deserialize"]),
};
    DECODE_WITHOUT_PATH: "untracked decodes into types other than primitives, text, dynamic documents, or derived unit enums decoded by `StrDeserializer`",
    TRAILING_JSON: "one-shot JSON reads that drop a deserializer built from a string or byte slice without consuming its input",
);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn untyped<'tcx>(cx: &LateContext<'tcx>, documents: &FxHashSet<DefId>, target: Ty<'tcx>) -> bool {
    let held = pointee(cx, target);
    held.is_primitive() || is_text(cx, held) || held.ty_adt_def().is_some_and(|document| documents.contains(&document.did()))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        match expr.kind {
            ExprKind::Path(written)
                if let Some(decoder) = cx.qpath_res(&written, expr.hir_id).opt_def_id().filter(|decoder| self.decoders.contains(decoder))
                    && !expanded_externally(cx, expr.span)
                    && let Some((decoded, _)) = result_parts(cx, cx.typeck_results().expr_ty(expr).fn_sig(cx.tcx).skip_binder().output())
                    && !untyped(cx, &self.documents, decoded) =>
            {
                let decoder = item_path(cx, decoder);
                let target = with_forced_trimmed_paths!(decoded.to_string());
                emit(cx, DECODE_WITHOUT_PATH, expr.hir_id, expr.span, format!("`{decoder}` decodes `{target}` without tracking the field path"), |diag| {
                    diag.help(HELP);
                });
            }
            ExprKind::Call(head, [deserializer])
                if let Some(operation) = fn_def_id(cx, expr)
                    && let ordinary = cx.tcx.opt_associated_item(operation).and_then(|item| item.trait_item_or_self().ok()).filter(|item| self.deserialize.contains(item))
                    && (ordinary.is_some() || self.tracked_read.contains(&operation))
                    && !expanded_externally(cx, expr.span) =>
            {
                let input = match deserializer.kind {
                    ExprKind::Call(_, [input, _]) if fn_def_id(cx, deserializer).is_some_and(|wrapper| self.track.contains(&wrapper)) => input,
                    _ => deserializer,
                };
                let tcx = cx.tcx;
                let origin = iter::successors(Some(input), |read| match read.kind {
                    ExprKind::AddrOf(_, Mutability::Mut, value) | ExprKind::Unary(UnOp::Deref, value) => Some(value),
                    _ if let Some(binding) = read.res_local_id()
                        && let Node::LetStmt(declaration) = tcx.parent_hir_node(binding)
                        && let Some(block) = get_enclosing_block(cx, binding) =>
                        declaration.init.filter(|_| {
                            tcx.hir_enclosing_body_owner(read.hir_id) == tcx.hir_enclosing_body_owner(binding)
                                && !tcx
                                    .hir_parent_iter(read.hir_id)
                                    .take_while(|(parent, _)| *parent != block.hir_id)
                                    .any(|(_, parent)| matches!(parent, Node::Expr(Expr { kind: ExprKind::Loop(..), .. })))
                                && local_used_once(cx, block, binding).is_some_and(|only| only.hir_id == read.hir_id)
                        }),
                    _ => None,
                })
                .last();
                origin.and_then(|candidate| fn_def_id(cx, candidate)).filter(|method| self.json.contains(method)).into_iter().for_each(|_| {
                    let span = match input.kind {
                        ExprKind::AddrOf(_, Mutability::Mut, value) => value.span,
                        _ => input.span,
                    };
                    emit(cx, TRAILING_JSON, expr.hir_id, span, "JSON input can contain trailing data after the decoded value", |diag| {
                        diag.help("keep the deserializer and call `Deserializer::end()` after successful decoding, or use a stream deserializer to read successive values");
                    });
                });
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
                if let Some(method) = ordinary
                    && let typeck = cx.typeck_results()
                    && let source = typeck.expr_ty(deserializer)
                    && !source.has_param()
                    && let source_adt = source.peel_refs().ty_adt_def()
                    && match source.peel_refs().kind() {
                        TyKind::Adt(adt, args) => {
                            let id = adt.did();
                            !(self.tracked.contains(&id)
                                || self.unit_deserializers.contains(&id)
                                || self.containers.contains(&id) && args.types().next().and_then(Ty::ty_adt_def).is_some_and(|iter| self.empty.contains(&iter.did())))
                        }
                        _ => true,
                    }
                    && result_parts(cx, typeck.expr_ty(expr)).is_some_and(|(decoded, _)| {
                        !untyped(cx, &self.documents, decoded)
                            && decoded.peel_refs().ty_adt_def().is_none_or(|held| {
                                !(source_adt.is_some_and(|adt| self.str_deserializers.contains(&adt.did()))
                                    && held.is_enum()
                                    && !delegated(held.did(), &[sym::from, sym::try_from])
                                    && held
                                        .variants()
                                        .iter()
                                        .all(|variant| variant.ctor_kind() == Some(CtorKind::Const) && !delegated(variant.def_id, &[Symbol::intern("with"), Symbol::intern("deserialize_with")]))
                                    && cx
                                        .tcx
                                        .non_blanket_impls_for_ty(cx.tcx.parent(method), decoded)
                                        .filter(|&implementation| cx.tcx.is_automatically_derived(implementation))
                                        .any(|implementation| cx.tcx.expn_that_defined(implementation).expn_data().macro_def_id.is_some_and(|derived| self.deserialize_derive.contains(&derived))))
                            })
                    })
                {
                    let source = with_forced_trimmed_paths!(source.to_string());
                    emit(cx, DECODE_WITHOUT_PATH, expr.hir_id, head.span, format!("`Deserialize::deserialize` decodes `{source}` without tracking the field path"), |diag| {
                        diag.help(HELP);
                    });
                }
            }
            _ => {}
        }
    }
}
