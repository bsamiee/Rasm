use core::{iter, slice};

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::source::snippet;
use clippy_utils::{expr_or_init, fn_def_id, get_parent_expr, is_self, last_path_segment, peel_hir_expr_while, sym};
use itertools::Itertools as _;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, Node, Pat, PatExpr, PatExprKind, PatKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::Ty;
use rustc_middle::ty::print::with_forced_trimmed_paths;

use crate::bodies::{fn_item_value, text_view};
use crate::definitions::{associated_trait, impl_owner, item_path, path, paths, resolve};
use crate::origins::{cargo_test_target, expanded_externally};
use crate::report::emit;
use crate::types::signature;

// --- [VALUES] --------------------------------------------------------------------------

const HELP: &str = "decode the document into a struct deriving `serde::Deserialize`";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
enum Document {
    Value,
    Map,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, _| {
    let documents = if cargo_test_target(tcx) { FxHashMap::default() } else { resolve(tcx, PathNS::Type, &[("serde_json::Value", Document::Value), ("serde_json::Map", Document::Map)]) };
    let built = paths(tcx, PathNS::Value, &["serde_json::Map::insert", "serde_json::Map::entry"]);
    let methods = documents
        .iter()
        .flat_map(|(&document, &kind)| {
            tcx.inherent_impls(document)
                .iter()
                .flat_map(|&implementation| tcx.associated_items(implementation).in_definition_order())
                .filter(|item| item.is_method() && !built.contains(&item.def_id))
                .map(move |method| (method.def_id, kind))
        })
        .collect();
} Pass {
    documents: FxHashMap<DefId, Document> = documents,
    methods: FxHashMap<DefId, Document> = methods,
    deserializers: FxHashSet<DefId> = paths(tcx, PathNS::Type, &["serde::de::Deserializer", "serde_core::de::Deserializer"]),
    schema: Option<DefId> = path(tcx, PathNS::Type, "schemars::Schema"),
}; UNTYPED_JSON_ACCESS: "JSON documents accessed by variant or fixed key as an untyped `serde_json::Value` or `Map` outside test targets");

impl Pass {
    fn document(&self, ty: Ty<'_>) -> Option<Document> { ty.peel_refs().opt_def_id().and_then(|document| self.documents.get(&document)).copied() }

    fn generated<'tcx>(&self, cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> bool {
        self.schema.is_some()
            && iter::successors(Some(value), |&part| match part.kind {
                ExprKind::Index(base, ..) | ExprKind::AddrOf(_, _, base) => Some(base),
                ExprKind::MethodCall(_, base, ..) | ExprKind::Call(_, [base, ..])
                    if let Some(owner) = fn_def_id(cx, part).and_then(|method| impl_owner(cx.tcx, method))
                        && (owner.opt_def_id() == self.schema || self.document(owner).is_some() || owner.is_diag_item(cx, sym::Option)) =>
                    Some(base),
                ExprKind::Path(_) => Some(expr_or_init(cx, part)).filter(|init| init.hir_id != part.hir_id),
                _ => None,
            })
            .any(|part| cx.typeck_results().expr_ty(part).peel_refs().opt_def_id() == self.schema)
    }

    fn delegated(&self, cx: &LateContext<'_>, source: &Expr<'_>) -> bool {
        let receiver = peel_hir_expr_while(source, |part| match part.kind {
            ExprKind::Field(base, _) | ExprKind::AddrOf(_, _, base) => Some(base),
            _ => None,
        });
        let contract = |binding| associated_trait(cx.tcx, cx.tcx.hir_enclosing_body_owner(binding).to_def_id());
        let keys = match source.kind {
            ExprKind::MethodCall(_, _, keys, _) | ExprKind::Call(_, [_, keys @ ..])
                if fn_def_id(cx, source).is_some_and(|method| self.methods.contains_key(&method) && cx.tcx.item_name(method) == sym::get) =>
                keys,
            ExprKind::Index(document, key, _) if self.document(cx.typeck_results().expr_ty(document)).is_some() => slice::from_ref(key),
            _ => &[],
        };
        receiver
            .res_local_id()
            .is_some_and(|binding| matches!(cx.tcx.parent_hir_node(binding), Node::Param(param) if is_self(param)) && contract(binding).is_some_and(|item| self.deserializers.contains(&item)))
            || keys
                .iter()
                .any(|key| key.peel_borrows().res_local_id().is_some_and(|binding| matches!(cx.tcx.parent_hir_node(binding), Node::Param(_)) && contract(binding).is_some_and(|item| !item.is_local())))
    }
}

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn fixed<'tcx>(cx: &LateContext<'tcx>, key: &'tcx Expr<'tcx>) -> Option<String> {
            let key = peel_hir_expr_while(key, |key| Some(expr_or_init(cx, key.peel_borrows())).filter(|initialized| initialized.hir_id != key.hir_id).or_else(|| text_view(cx, key)));
            Some(match ConstEvalCtxt::new(cx).eval(key)? {
                Constant::Str(text) => format!("{text:?}"),
                Constant::Int(index) => index.to_string(),
                _ => snippet(cx, key.span, "..").into_owned(),
            })
        }

        let accessed = |method: Option<DefId>, arguments: &'tcx [Expr<'tcx>], operand: Option<&'tcx Expr<'tcx>>| {
            let method = method?;
            let kind = *self.methods.get(&method)?;
            (!operand.is_some_and(|value| self.generated(cx, value))).then_some(())?;
            let access = match (kind, arguments.iter().find_map(|key| fixed(cx, key))) {
                (_, Some(key)) => Some(format!("reads `{key}` from an untyped JSON document")),
                (Document::Value, None)
                    if arguments.is_empty()
                        && let output = signature(cx.tcx, method).output()
                        && !output.is_bool()
                        && self.document(output).is_none()
                        && !operand.is_some_and(|operand| self.delegated(cx, operand)) =>
                    Some(String::from("reads an untyped JSON document by variant")),
                (Document::Value | Document::Map, None) => None,
            }?;
            Some(with_forced_trimmed_paths!(format!("`{}` {access}", item_path(cx, method))))
        };

        if !expanded_externally(cx, expr.span)
            && let Some((span, message)) = match expr.kind {
                ExprKind::MethodCall(segment, receiver, arguments, _) =>
                    accessed(fn_def_id(cx, expr), arguments, Some(receiver)).map(|message| (segment.ident.span.to(expr.span.shrink_to_hi()), message)),
                ExprKind::Call(_, [operand, arguments @ ..]) => accessed(fn_def_id(cx, expr), arguments, Some(operand)).map(|message| (expr.span, message)),
                ExprKind::Path(_) => {
                    let receiver = get_parent_expr(cx, expr).and_then(|call| if let ExprKind::MethodCall(_, receiver, ..) = call.kind { Some(receiver) } else { None });
                    fn_item_value(cx, expr).and_then(|function| accessed(Some(function), &[], receiver)).map(|message| (expr.span, message))
                }
                ExprKind::Index(..)
                    if !get_parent_expr(cx, expr).is_some_and(|outer| matches!(outer.kind, ExprKind::Index(inner, ..) if inner.hir_id == expr.hir_id))
                        && let keys = iter::successors(Some(expr), |indexed| if let ExprKind::Index(document, ..) = indexed.kind { Some(document) } else { None })
                            .map_while(|indexed| match indexed.kind {
                                ExprKind::Index(document, key, _) if self.document(cx.typeck_results().expr_ty(document)).is_some() => fixed(cx, key),
                                _ => None,
                            })
                            .collect::<Vec<_>>()
                        && !keys.is_empty()
                        && !self.generated(cx, expr) =>
                    Some((expr.span, format!("indexing reads `{}` from an untyped JSON document", keys.iter().rev().format_with("", |key, write| write(&format_args!("[{key}]")))))),
                _ => None,
            }
        {
            emit(cx, UNTYPED_JSON_ACCESS, expr.hir_id, span, message, |diag| _ = diag.help(HELP));
        }
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        if let PatKind::TupleStruct(qpath, ..) | PatKind::Struct(qpath, ..) | PatKind::Expr(&PatExpr { kind: PatExprKind::Path(qpath), .. }) = pat.kind
            && !expanded_externally(cx, pat.span)
            && self.document(cx.typeck_results().pat_ty(pat)) == Some(Document::Value)
            && !cx
                .tcx
                .hir_parent_iter(pat.hir_id)
                .find(|(_, node)| !matches!(node, Node::Pat(_) | Node::PatField(_) | Node::Arm(_)))
                .and_then(|(_, node)| match node {
                    Node::LetStmt(local) => local.init,
                    Node::Expr(&Expr { kind: ExprKind::Match(scrutinee, ..), .. }) => Some(scrutinee),
                    Node::Expr(&Expr { kind: ExprKind::Let(binding), .. }) => Some(binding.init),
                    _ => None,
                })
                .is_some_and(|scrutinee| self.generated(cx, scrutinee) || self.delegated(cx, scrutinee))
        {
            emit(cx, UNTYPED_JSON_ACCESS, pat.hir_id, pat.span, format!("`Value::{}` pattern reads an untyped JSON document by variant", last_path_segment(&qpath).ident), |diag| _ = diag.help(HELP));
        }
    }
}
