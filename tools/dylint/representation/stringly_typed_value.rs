use core::iter;
use core::ops::ControlFlow;

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::diagnostics::{span_lint_and_help, span_lint_hir_and_then};
use clippy_utils::macros::matching_root_macro_call;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::visitors::for_each_expr;
use clippy_utils::{fn_def_id, get_parent_expr, peel_blocks, peel_hir_expr_while, sym};
use itertools::Itertools as _;
use rustc_ast::LitKind;
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap, FxHashSet, FxIndexMap, FxIndexSet};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{BinOpKind, Expr, ExprKind, LetStmt, MatchSource, Node, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, AdtDef, Ty, TyCtxt};
use rustc_span::{Span, Spanned, Symbol};

use super::text_view;
use crate::{Access, Place, access, associated_trait, constructed, expanded_externally, exported, fn_item_value, impl_owner, in_test, is_text, literal_or_const, paths, place};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    collections: FxHashSet<DefId>,
    interned: FxHashSet<DefId>,
    branches: FxIndexMap<Place, (Vec<Span>, FxIndexSet<Symbol>)> = FxIndexMap::with_hasher(FxBuildHasher),
    written: FxHashMap<Place, Option<FxIndexSet<Symbol>>> = FxHashMap::with_hasher(FxBuildHasher),
    keyed: FxIndexMap<Place, (Vec<Span>, FxIndexSet<Symbol>)> = FxIndexMap::with_hasher(FxBuildHasher),
}

lint! {
    Pass;
    STRINGLY_TYPED_VALUE:
        "text fields, statics, parameters, and locals branched on by string literal, text-keyed maps and sets addressed by string literal keys, and interned names compared by their text",
}

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>) -> Self {
        Self {
            collections: [sym::HashMap, sym::BTreeMap, sym::HashSet, sym::BTreeSet]
                .into_iter()
                .filter_map(|collection| tcx.get_diagnostic_item(collection))
                .chain(paths(tcx, PathNS::Type, &["indexmap::IndexMap", "indexmap::IndexSet"]))
                .collect(),
            interned: paths(tcx, PathNS::Value, &["xot::Xot::local_name_str", "xot::Xot::uri_str", "xot::Xot::namespace_str", "xot::Xot::prefix_str"]),
            ..
        }
    }

    fn write<'tcx>(&mut self, cx: &LateContext<'tcx>, written: Place, value: Option<&'tcx Expr<'tcx>>) {
        if value.is_none_or(|value| is_text(cx, cx.typeck_results().expr_ty(value))) {
            let closed = self.written.entry(written).or_insert_with(|| Some(FxIndexSet::default()));
            if let Some(tags) = closed
                && let Some(tag) = value.and_then(|value| tag(cx, value))
            {
                tags.insert(tag);
            } else {
                *closed = None;
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tag<'tcx>(cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> Option<Symbol> {
    let Constant::Str(text) = ConstEvalCtxt::new(cx).eval(peel_hir_expr_while(peel_blocks(value), |inner| text_view(cx, inner)))? else {
        return None;
    };
    Some(Symbol::intern(&text))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let body_of = |item: DefId| cx.tcx.hir_maybe_body_owned_by(item.as_local()?);
        let method_owner = || fn_def_id(cx, expr).and_then(|method| impl_owner(cx.tcx, method));
        let authored = || (!expanded_externally(cx, expr.span) || matching_root_macro_call(cx, expr.span, sym::matches_macro).is_some()) && !in_test(cx.tcx, expr.hir_id);
        let operand = |inner: &'tcx Expr<'tcx>| {
            if let ExprKind::AddrOf(_, _, operand) | ExprKind::Unary(UnOp::Deref, operand) = inner.kind { Some(operand) } else { None }
        };
        let decoded = |body: &'tcx Expr<'tcx>| {
            let value = peel_hir_expr_while(peel_blocks(body), |inner| match inner.kind {
                ExprKind::Ret(Some(returned)) | ExprKind::Break(_, Some(returned)) => Some(peel_blocks(returned)),
                ExprKind::Call(_, [argument])
                    if let Some(variant) = fn_def_id(cx, inner).ctor_parent(cx)
                        && let Some(LangItem::OptionSome | LangItem::ResultOk) = cx.tcx.lang_items().from_def_id(variant) =>
                    Some(argument),
                _ => None,
            });
            matches!(value.kind, ExprKind::Lit(Spanned { node: LitKind::Bool(_), .. }))
                || typeck.expr_ty(value).ty_adt_def().is_some_and(AdtDef::is_enum) && (constructed(typeck, value).is_some() || literal_or_const(typeck, value))
        };
        let listed = |list: &'tcx Expr<'tcx>| {
            let list = peel_hir_expr_while(list.peel_borrows(), |inner| match inner.kind {
                ExprKind::MethodCall(segment, receiver, [], _) if matches!(segment.ident.name, sym::iter | sym::into_iter) => Some(receiver.peel_borrows()),
                _ => None,
            });
            let source = match list.kind {
                ExprKind::Path(path) if let Res::Def(DefKind::Const | DefKind::Static { .. }, item) = cx.qpath_res(&path, list.hir_id) => peel_blocks(body_of(item)?.value),
                _ => list,
            };
            let ExprKind::Array(items) = source.kind else {
                return None;
            };
            items.iter().map(|item| if let ExprKind::Lit(literal) = peel_blocks(item).kind { literal.node.str() } else { None }).collect::<Option<Vec<_>>>()
        };

        let compared = match expr.kind {
            ExprKind::Match(scrutinee, arms, MatchSource::Normal) if is_text(cx, typeck.expr_ty(scrutinee)) => {
                let tagged = arms
                    .iter()
                    .filter_map(|arm| {
                        let mut tags = Vec::new();
                        let literal = arm.pat.walk_short(|pat| match pat.kind {
                            PatKind::Expr(stated) if let Some(Constant::Str(text)) = ConstEvalCtxt::new(cx).eval_pat_expr(stated) => {
                                tags.push(Symbol::intern(&text));
                                true
                            }
                            PatKind::Or(_) | PatKind::Ref(..) | PatKind::Deref(_) => true,
                            _ => false,
                        });
                        literal.then_some((tags, arm.body))
                    })
                    .collect::<Vec<_>>();
                (!tagged.iter().all(|(_, body)| decoded(body))).then(|| (scrutinee, tagged.into_iter().flat_map(|(tags, _)| tags).collect()))
            }
            ExprKind::Binary(Spanned { node: BinOpKind::Eq | BinOpKind::Ne, .. }, left, right) =>
                [(left, right), (right, left)].into_iter().filter(|(subject, _)| is_text(cx, typeck.expr_ty(subject))).find_map(|(subject, other)| Some((subject, vec![tag(cx, other)?]))).filter(
                    |_| {
                        !iter::successors(get_parent_expr(cx, expr), |outer| get_parent_expr(cx, outer))
                            .find(|outer| !matches!(outer.kind, ExprKind::DropTemps(_)))
                            .is_some_and(|outer| matches!(outer.kind, ExprKind::If(_, then, _) if decoded(then)))
                    },
                ),
            ExprKind::MethodCall(segment, receiver, [subject], _) if segment.ident.name == sym::contains && method_owner().is_some_and(Ty::is_slice) && is_text(cx, typeck.expr_ty(subject)) =>
                listed(receiver).filter(|tags| !tags.is_empty()).map(|tags| (subject, tags)),
            _ => None,
        };
        if let Some((subject, tags)) = compared
            && authored()
        {
            let value = peel_hir_expr_while(subject, |inner| text_view(cx, inner));
            match place(cx, value) {
                Some(held) => {
                    let (sites, stated) = self.branches.entry(held).or_default();
                    sites.push(expr.span.source_callsite());
                    stated.extend(tags);
                }
                None if let ExprKind::Match(..) | ExprKind::Binary(..) = expr.kind
                    && let Some(callee) = fn_def_id(cx, value)
                    && (self.interned.contains(&callee)
                        || body_of(callee).is_some_and(|body| {
                            let owned = cx.tcx.typeck_body(body.id());
                            for_each_expr(cx.tcx, body.value, |inner| match owned.type_dependent_def_id(inner.hir_id) {
                                Some(method) if self.interned.contains(&method) => ControlFlow::Break(()),
                                Some(_) | None => ControlFlow::Continue(()),
                            })
                            .is_some()
                        })) =>
                    span_lint_and_help(
                        cx,
                        STRINGLY_TYPED_VALUE,
                        subject.span,
                        format!("text from `{}` is compared with string literals", cx.tcx.def_path_str(callee)),
                        None,
                        "look up each name once through `Xot::name` or `Xot::add_name` and compare its `NameId`",
                    ),
                None => {}
            }
        }
        if let ExprKind::MethodCall(_, collection, [key, ..], _) | ExprKind::Index(collection, key, _) = expr.kind
            && let ty::Adt(keyed, args) = typeck.expr_ty_adjusted(collection).peel_refs().kind()
            && self.collections.contains(&keyed.did())
            && (matches!(expr.kind, ExprKind::Index(..)) || method_owner().and_then(Ty::ty_adt_def) == Some(*keyed))
            && is_text(cx, args.type_at(0))
            && let Some(held) = place(cx, peel_hir_expr_while(collection, operand))
            && let Some(literals) = tag(cx, key).map(|literal| vec![literal]).or_else(|| {
                let binding = peel_hir_expr_while(key, operand).res_local_id()?;
                let [(_, Node::Param(_)), (_, Node::Expr(_)), (_, Node::Expr(Expr { kind: ExprKind::MethodCall(_, list, ..), .. }))] = cx.tcx.hir_parent_iter(binding).next_array()? else {
                    return None;
                };
                listed(list)
            })
            && authored()
        {
            let (sites, keys) = self.keyed.entry(held).or_default();
            sites.push(key.span);
            keys.extend(literals);
        }

        let built = constructed(typeck, expr)
            .into_iter()
            .flat_map(|(_, fields)| fields)
            .filter(|(field, _)| is_text(cx, cx.tcx.type_of(field.did).instantiate_identity().skip_normalization()))
            .filter_map(|(field, value)| Some((Place::Field(field.did.as_local()?), Some(value))));
        let assigned = place(cx, expr).filter(|_| is_text(cx, typeck.expr_ty(expr))).and_then(|held| match access(cx, expr) {
            Access::Assigned(value) => Some((held, Some(value))),
            Access::Mutated => Some((held, None)),
            Access::Copied | Access::Borrowed | Access::Moved => None,
        });
        let passed = match expr.kind {
            ExprKind::MethodCall(_, receiver, arguments, _) | ExprKind::Call(receiver, arguments) =>
                fn_def_id(cx, expr).and_then(body_of).map(|body| iter::zip(body.params.iter().rev(), iter::chain([receiver], arguments).rev().map(Some))),
            _ => None,
        };
        let named = fn_item_value(cx, expr).and_then(body_of).map(|body| iter::zip(body.params, iter::repeat(None)));
        let parameters = passed.into_iter().flatten().chain(named.into_iter().flatten()).map(|(parameter, value)| (Place::Parameter(parameter.pat.hir_id), value));
        for (held, value) in built.chain(assigned).chain(parameters) {
            self.write(cx, held, value);
        }
    }

    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if let PatKind::Binding(_, binding, _, None) = local.pat.kind
            && local.init.is_some()
        {
            self.write(cx, Place::Local(binding), local.init);
        }
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        for (held, (sites, mut tags)) in self.branches.drain(..) {
            let (kind, owner) = match held {
                Place::Field(item) | Place::Static(item) => (Some(cx.tcx.def_descr(item.to_def_id())), Some(item)),
                Place::Parameter(binding) => (None, Some(cx.tcx.hir_enclosing_body_owner(binding))),
                Place::Local(_) => (None, None),
            };
            let closable = owner.is_none_or(|owner| cx.tcx.def_kind(owner) != DefKind::Closure && associated_trait(cx.tcx, owner.to_def_id()).is_none() && !exported(cx, owner));
            tags.extend(self.written.get(&held).filter(|_| closable).into_iter().flatten().flatten());
            if tags.len() > 1 {
                let name = held.name(cx);
                let message = format!("{}`{name}` holds one of `\"{}\"` as text", kind.map_or_default(|kind| format!("{kind} ")), tags.iter().format("\"`, `\""));
                span_lint_hir_and_then(cx, STRINGLY_TYPED_VALUE, held.hir_id(cx), held.span(cx), message, |diag| {
                    diag.span_note(sites, "branched on here");
                    diag.help(format!("rebuild the branches over the value `{name}` stands for, read from the type, member, or host stating it"));
                });
            }
        }
        for (held, (sites, keys)) in self.keyed.drain(..).filter(|(_, (_, keys))| keys.len() > 1) {
            let name = held.name(cx);
            let message = format!("text-keyed `{name}` is addressed by fixed keys `\"{}\"`", keys.iter().format("\"`, `\""));
            span_lint_hir_and_then(cx, STRINGLY_TYPED_VALUE, held.hir_id(cx), held.span(cx), message, |diag| {
                diag.span_note(sites, "addressed here");
                diag.help(format!("replace `{name}` with a struct holding a field per key, or key it by the value each key stands for"));
            });
        }
    }
}
