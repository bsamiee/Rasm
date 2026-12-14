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
use rustc_middle::ty::{Ty, TyCtxt, TyKind, TypeVisitableExt as _};
use rustc_span::Symbol;

use crate::{Shared, emit, expanded_externally, is_text, paths, result_parts};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    deserialize: FxHashSet<DefId>,
    value: FxHashSet<DefId>,
    tracked: FxHashSet<DefId>,
    tracked_read: FxHashSet<DefId>,
    track: FxHashSet<DefId>,
    json: FxHashSet<DefId>,
    str_deserializers: FxHashSet<DefId>,
    unit_deserializers: FxHashSet<DefId>,
    containers: FxHashSet<DefId>,
    empty: FxHashSet<DefId>,
    deserialize_derive: FxHashSet<DefId>,
}

lint!(Pass;
    DECODE_WITHOUT_PATH: "`Deserialize::deserialize` calls on concrete untracked deserializers that may supply nested data",
    TRAILING_JSON: "One-shot JSON deserialization that drops its deserializer without consuming the input",
);

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self {
            deserialize: paths(tcx, PathNS::Value, &["serde::de::Deserialize::deserialize", "serde_core::de::Deserialize::deserialize"]),
            value: paths(tcx, PathNS::Type, &["serde_json::value::Value"]),
            tracked: paths(tcx, PathNS::Type, &["serde_path_to_error::Deserializer"]),
            tracked_read: paths(tcx, PathNS::Value, &["serde_path_to_error::deserialize"]),
            track: paths(tcx, PathNS::Value, &["serde_path_to_error::Deserializer::new"]),
            json: paths(tcx, PathNS::Value, &["serde_json::Deserializer::from_str", "serde_json::Deserializer::from_slice"]),
            str_deserializers: paths(tcx, PathNS::Type, &["serde::de::value::StrDeserializer"]),
            unit_deserializers: paths(tcx, PathNS::Type, &["serde::de::value::UnitDeserializer", "serde_core::de::value::UnitDeserializer"]),
            containers: paths(
                tcx,
                PathNS::Type,
                &["serde::de::value::MapDeserializer", "serde_core::de::value::MapDeserializer", "serde::de::value::SeqDeserializer", "serde_core::de::value::SeqDeserializer"],
            ),
            empty: paths(tcx, PathNS::Type, &["core::iter::Empty"]),
            deserialize_derive: paths(tcx, PathNS::Macro, &["serde::Deserialize"]),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let ExprKind::Call(head, [deserializer]) = expr.kind
            && let Some(operation) = fn_def_id(cx, expr)
            && let ordinary = cx.tcx.opt_associated_item(operation).and_then(|item| item.trait_item_or_self().ok()).filter(|item| self.deserialize.contains(item))
            && (ordinary.is_some() || self.tracked_read.contains(&operation))
            && !expanded_externally(cx, expr.span)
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
                                        .non_blanket_impls_for_ty(cx.tcx.parent(method), decoded)
                                        .filter(|&implementation| cx.tcx.is_automatically_derived(implementation))
                                        .any(|implementation| cx.tcx.expn_that_defined(implementation).expn_data().macro_def_id.is_some_and(|derived| self.deserialize_derive.contains(&derived))))
                        })
                })
            {
                let source = with_forced_trimmed_paths!(source.to_string());
                emit(cx, DECODE_WITHOUT_PATH, expr.hir_id, head.span, format!("`Deserialize::deserialize` decodes `{source}` without tracking the field path"), |diag| {
                    diag.help("decode through `serde_path_to_error::deserialize`");
                });
            }
        }
    }
}
