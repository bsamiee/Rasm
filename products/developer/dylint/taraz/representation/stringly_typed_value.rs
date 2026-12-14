use core::iter;

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::macros::matching_root_macro_call;
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _, MaybeResPath as _};
use clippy_utils::{fn_def_id, get_parent_expr, peel_blocks, peel_hir_expr_while, sym};
use itertools::Itertools as _;
use rustc_ast::LitKind;
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap, FxHashSet, FxIndexMap, FxIndexSet};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::DefId;
use rustc_hir::{BinOpKind, Expr, ExprKind, LetStmt, MatchSource, Node, Pat, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, AdtDef, Ty, TyCtxt};
use rustc_span::{Span, Spanned, Symbol};

use super::text_view;
use crate::{Access, Place, Shared, access, associated_trait, constructed, emit, expanded_externally, exported, fn_item_value, impl_owner, in_test, is_text, literal_or_const, paths, place, resolve};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    collections: FxHashSet<DefId>,
    interned: FxHashMap<DefId, &'static str>,
    branches: FxIndexMap<Place, (Vec<Span>, FxIndexSet<Symbol>)> = FxIndexMap::with_hasher(FxBuildHasher),
    written: FxHashMap<Place, Option<FxIndexSet<Symbol>>> = FxHashMap::with_hasher(FxBuildHasher),
    keyed: FxIndexMap<Place, (Vec<Span>, FxIndexSet<Symbol>)> = FxIndexMap::with_hasher(FxBuildHasher),
}

lint! {
    Pass;
    STRINGLY_TYPED_VALUE:
        "text fields, statics, parameters, and locals branched on by string literal, text-keyed maps and sets addressed by literal keys, and interned XML namespaces and prefixes compared by text",
}

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self {
            collections: [sym::HashMap, sym::BTreeMap, sym::HashSet, sym::BTreeSet]
                .into_iter()
                .filter_map(|collection| tcx.get_diagnostic_item(collection))
                .chain(paths(tcx, PathNS::Type, &["indexmap::IndexMap", "indexmap::IndexSet"]))
                .collect(),
            interned: resolve(
                tcx,
                PathNS::Value,
                &[
                    ("xot::Xot::uri_str", "look up the URI through `Xot::namespace` and compare the ID from `Xot::namespace_for_name`"),
                    ("xot::Xot::namespace_str", "look up the URI through `Xot::namespace` and compare its `NamespaceId`"),
                    ("xot::Xot::prefix_str", "look up the prefix through `Xot::prefix` and compare its `PrefixId`"),
                ],
            ),
            ..
        }
    }

    fn write<'tcx>(&mut self, cx: &LateContext<'tcx>, written: Place, value: Option<&'tcx Expr<'tcx>>) {
        if value.is_none_or(|value| is_text(cx, cx.typeck_results().expr_ty(value))) {
            let closed = self.written.entry(written).or_insert_with(|| Some(FxIndexSet::default()));
            *closed = closed.take().and_then(|mut tags| {
                tags.insert(tag(cx, value?)?);
                Some(tags)
            });
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tag<'tcx>(cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> Option<Symbol> {
    if let Constant::Str(text) = ConstEvalCtxt::new(cx).eval(peel_hir_expr_while(peel_blocks(value), |inner| text_view(cx, inner)))? { Some(Symbol::intern(&text)) } else { None }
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
        let record = |(sites, stated): &mut (Vec<Span>, FxIndexSet<Symbol>), site: Span, tags: Vec<Symbol>| {
            sites.push(site);
            stated.extend(tags);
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
            match source.kind {
                ExprKind::Array(items) => items.iter().map(|item| if let ExprKind::Lit(literal) = peel_blocks(item).kind { literal.node.str() } else { None }).collect::<Option<Vec<_>>>(),
                _ => None,
            }
        };

        let literals = |pat: &'tcx Pat<'tcx>| {
            let mut tags = Vec::new();
            pat.walk_short(|inner| match inner.kind {
                PatKind::Expr(stated) => ConstEvalCtxt::new(cx)
                    .eval_pat_expr(stated)
                    .and_then(|constant| if let Constant::Str(text) = constant { Some(Symbol::intern(&text)) } else { None })
                    .map(|tag| tags.push(tag))
                    .is_some(),
                PatKind::Or(_) | PatKind::Ref(..) | PatKind::Deref(_) => true,
                _ => false,
            })
            .then_some(tags)
        };

        let compared = match expr.kind {
            ExprKind::Match(scrutinee, arms, MatchSource::Normal) if is_text(cx, typeck.expr_ty(scrutinee)) => {
                let tagged = arms.iter().filter_map(|arm| Some((literals(arm.pat)?, arm.body))).collect::<Vec<_>>();
                tagged.iter().any(|(_, body)| !decoded(body)).then(|| (scrutinee, tagged.into_iter().flat_map(|(tags, _)| tags).collect()))
            }
            ExprKind::Binary(Spanned { node: BinOpKind::Eq | BinOpKind::Ne, .. }, left, right)
                if let Some((subject, literal)) =
                    [(left, right), (right, left)].into_iter().filter(|(subject, _)| is_text(cx, typeck.expr_ty(subject))).find_map(|(subject, other)| Some((subject, tag(cx, other)?)))
                    && !iter::successors(get_parent_expr(cx, expr), |outer| get_parent_expr(cx, outer))
                        .find(|outer| !matches!(outer.kind, ExprKind::DropTemps(_)))
                        .is_some_and(|outer| matches!(outer.kind, ExprKind::If(_, then, _) if decoded(then))) =>
                Some((subject, vec![literal])),
            ExprKind::MethodCall(segment, receiver, [subject], _) if segment.ident.name == sym::contains && method_owner().is_some_and(Ty::is_slice) && is_text(cx, typeck.expr_ty(subject)) =>
                listed(receiver).filter(|tags| !tags.is_empty()).map(|tags| (subject, tags)),
            _ => None,
        };
        compared.filter(|_| authored()).into_iter().for_each(|(subject, tags)| {
            let value = peel_hir_expr_while(subject, |inner| text_view(cx, inner));
            match place(cx, value) {
                Some(held) => record(self.branches.entry(held).or_default(), expr.span.source_callsite(), tags),
                None if !self.interned.is_empty()
                    && let ExprKind::Match(..) | ExprKind::Binary(..) = expr.kind
                    && let Some(callee) = fn_def_id(cx, value)
                    && let Some(&comparison) = self.interned.get(&callee).or_else(|| {
                        let body = body_of(callee)?;
                        let returned = peel_blocks(body.value);
                        let owned = cx.tcx.typeck_body(body.id());
                        let origin = match returned.kind {
                            ExprKind::MethodCall(..) => owned.type_dependent_def_id(returned.hir_id),
                            ExprKind::Call(function, _) => function.res(owned).opt_def_id(),
                            _ => None,
                        }?;
                        self.interned.get(&origin)
                    }) =>
                    emit(cx, STRINGLY_TYPED_VALUE, subject.hir_id, subject.span, format!("text from `{}` is compared with string literals", cx.tcx.def_path_str(callee)), |diag| {
                        _ = diag.help(comparison);
                    }),
                None => {}
            }
        });
        let keyed = || {
            if let ExprKind::MethodCall(_, collection, [key, ..], _) | ExprKind::Index(collection, key, _) = expr.kind
                && let ty::Adt(keyed, args) = typeck.expr_ty_adjusted(collection).peel_refs().kind()
                && self.collections.contains(&keyed.did())
                && (matches!(expr.kind, ExprKind::Index(..)) || method_owner().and_then(Ty::ty_adt_def) == Some(*keyed))
                && is_text(cx, args.type_at(0))
                && let Some(held) = place(cx, peel_hir_expr_while(collection, operand))
                && let Some(keys) = tag(cx, key).map(|literal| vec![literal]).or_else(|| match cx.tcx.hir_parent_iter(peel_hir_expr_while(key, operand).res_local_id()?).next_chunk() {
                    Ok([(_, Node::Param(_)), (_, Node::Expr(_)), (_, Node::Expr(Expr { kind: ExprKind::MethodCall(_, list, ..), .. }))]) => listed(list),
                    _ => None,
                })
                && authored()
            {
                Some((held, key.span, keys))
            } else {
                None
            }
        };
        keyed().into_iter().for_each(|(held, span, keys)| record(self.keyed.entry(held).or_default(), span, keys));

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
        built.chain(assigned).chain(parameters).for_each(|(held, value)| self.write(cx, held, value));
    }

    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if let LetStmt { pat: &Pat { kind: PatKind::Binding(_, binding, _, None), .. }, init: init @ Some(_), .. } = *local {
            self.write(cx, Place::Local(binding), init);
        }
    }

    fn check_crate_post(&mut self, cx: &LateContext<'tcx>) {
        let branched = self.branches.drain(..).filter_map(|(held, (sites, mut tags))| {
            let (kind, owner) = match held {
                Place::Field(item) | Place::Static(item) => (Some(cx.tcx.def_descr(item.to_def_id())), Some(item)),
                Place::Parameter(binding) => (None, Some(cx.tcx.hir_enclosing_body_owner(binding))),
                Place::Local(_) => (None, None),
            };
            let closable = owner.is_none_or(|owner| cx.tcx.def_kind(owner) != DefKind::Closure && associated_trait(cx.tcx, owner.to_def_id()).is_none() && !exported(cx, owner));
            tags.extend(self.written.get(&held).filter(|_| closable).into_iter().flatten().flatten());
            (tags.len() > 1).then(|| {
                let name = held.name(cx);
                let subject = format!("`{name}`");
                let message = format!("{} holds one of `\"{}\"` as text", iter::chain(kind, [subject.as_str()]).format(" "), tags.iter().format("\"`, `\""));
                let help = format!("rebuild the branches over the value `{name}` stands for, read from the type, member, or host stating it");
                (held, message, sites, "branched on here", help)
            })
        });
        let addressed = self.keyed.drain(..).filter(|(_, (_, keys))| keys.len() > 1).map(|(held, (sites, keys))| {
            let name = held.name(cx);
            let message = format!("text-keyed `{name}` is addressed by fixed keys `\"{}\"`", keys.iter().format("\"`, `\""));
            let help = format!("replace `{name}` with a struct holding a field per key, or key it by the value each key stands for");
            (held, message, sites, "addressed here", help)
        });
        branched.chain(addressed).for_each(|(held, message, sites, note, help)| {
            emit(cx, STRINGLY_TYPED_VALUE, held.hir_id(cx), held.span(cx), message, |diag| {
                diag.span_note(sites, note);
                diag.help(help);
            });
        });
    }
}
