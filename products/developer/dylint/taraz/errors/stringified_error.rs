use core::ops::ControlFlow;

use clippy_utils::macros::{FormatArgsStorage, find_format_arg_expr, first_node_macro_backtrace, macro_backtrace};
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::ty::implements_trait;
use clippy_utils::{ExprUseNode, fn_def_id, fn_def_id_with_node_args, get_expr_use_site, get_parent_expr_for_hir, peel_blocks, peel_hir_expr_while, sym};
use itertools::{Either, Itertools as _};
use rustc_ast::{BinOp, BinOpKind, FormatArgsPiece, UnOp};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_data_structures::sso::SsoHashSet;
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::{self, Visitor};
use rustc_hir::{Body, Expr, ExprKind, HirId, LetStmt, MatchSource, Node, Pat, PatKind};
use rustc_hir_typeck::expr_use_visitor::{Delegate, ExprUseVisitor, PlaceBase, PlaceWithHirId};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::hir::nested_filter;
use rustc_middle::mir::FakeReadCause;
use rustc_middle::ty::{self, Ty, TyCtxt, TypeVisitableExt as _, UpvarId, UpvarPath};
use rustc_trait_selection::regions::test_region_obligations;
use rustc_trait_selection::traits::{Obligation, ObligationCause, ObligationCtxt};

use super::{text_source, untyped_kind};
use crate::macros::{assertions, cargo_test_target};
use crate::{Renderings, Shared, associated_trait, constructed, emit, expanded_externally, fn_item_value, impl_owner, in_test, is_error, is_text, parameter, path, paths, pointee, result_parts, signature};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr)]
#[strum(serialize_all = "lowercase")]
enum Sink {
    Compared,
    #[strum(serialize = "passed as text")]
    Passed,
    Returned,
    Stored,
    #[strum(serialize = "stored")]
    Source,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Rendering {
    Produced(LocalDefId),
    Deferred(DefId),
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass<'tcx> {
    format_args: FormatArgsStorage,
    renderings: Renderings,
    assertions: FxHashSet<DefId>,
    test_target: bool,
    calls: FxHashMap<DefId, (&'static [usize], ControlFlow<Sink>)>,
    applied: FxHashSet<DefId>,
    io_error: Option<DefId>,
    uses: FxHashMap<LocalDefId, Uses<'tcx>>,
}

lint!(Pass<'_>; STRINGIFIED_ERROR: "errors rendered to text that is stored, returned, or compared, and values rendered to text that is compared, text adapters aside");

impl Pass<'_> {
    pub(crate) fn new(tcx: TyCtxt<'_>, shared: &Shared) -> Self {
        let calls: [(&[&str], &'static [usize], ControlFlow<Sink>); _] = [
            (
                &[
                    "str::contains",
                    "str::starts_with",
                    "str::ends_with",
                    "str::eq_ignore_ascii_case",
                    "str::eq_ignore_case_unnormalized",
                    "std::collections::BTreeSet::contains",
                    "std::collections::HashSet::contains",
                    "std::collections::BTreeMap::contains_key",
                    "std::collections::HashMap::contains_key",
                ],
                &[0, 1],
                ControlFlow::Break(Sink::Compared),
            ),
            (&["slice::join"], &[0, 1], ControlFlow::Continue(())),
            (
                &[
                    "core::option::Option::unwrap_or_default",
                    "core::option::Option::as_deref",
                    "str::split_once",
                    "str::trim_start",
                    "str::trim_end",
                    "str::trim_ascii",
                    "str::trim_ascii_start",
                    "str::trim_ascii_end",
                    "str::to_lowercase",
                    "str::to_uppercase",
                    "str::to_ascii_lowercase",
                    "str::to_ascii_uppercase",
                ],
                &[0],
                ControlFlow::Continue(()),
            ),
            (&["alloc::vec::Vec::push"], &[1], ControlFlow::Break(Sink::Stored)),
        ];
        Self {
            format_args: shared.format_args.clone(),
            renderings: shared.renderings.clone(),
            assertions: assertions(tcx),
            test_target: cargo_test_target(tcx),
            calls: calls.into_iter().flat_map(|(listed, positions, flow)| paths(tcx, PathNS::Value, listed).into_iter().map(move |callee| (callee, (positions, flow)))).collect(),
            applied: paths(tcx, PathNS::Value, &["core::option::Option::map", "core::result::Result::map", "core::result::Result::map_err"]),
            io_error: path(tcx, PathNS::Type, "std::io::Error"),
            uses: FxHashMap::default(),
        }
    }
}

struct Uses<'tcx> {
    tcx: TyCtxt<'tcx>,
    ends: FxHashMap<HirId, usize>,
    reads: Vec<(HirId, &'tcx Expr<'tcx>)>,
    mutations: FxHashMap<HirId, Vec<HirId>>,
    analyzed: FxHashSet<LocalDefId>,
}

impl<'tcx> Delegate<'tcx> for Uses<'tcx> {
    fn consume(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn use_cloned(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn borrow(&mut self, place_with_id: &PlaceWithHirId<'tcx>, diag_expr_id: HirId, bk: ty::BorrowKind) {
        match bk {
            ty::BorrowKind::Mutable => self.mutate(place_with_id, diag_expr_id),
            ty::BorrowKind::Immutable | ty::BorrowKind::UniqueImmutable => (),
        }
    }

    fn mutate(&mut self, assignee_place: &PlaceWithHirId<'tcx>, diag_expr_id: HirId) {
        match assignee_place.place.base {
            PlaceBase::Local(binding) | PlaceBase::Upvar(UpvarId { var_path: UpvarPath { hir_id: binding }, .. }) => self.mutations.entry(binding).or_default().push(diag_expr_id),
            PlaceBase::Rvalue | PlaceBase::StaticItem => (),
        }
    }

    fn bind(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn fake_read(&mut self, _: &PlaceWithHirId<'tcx>, _: FakeReadCause, _: HirId) {}
}

impl<'tcx> Visitor<'tcx> for Uses<'tcx> {
    type NestedFilter = nested_filter::OnlyBodies;

    fn maybe_tcx(&mut self) -> Self::MaybeTyCtxt { self.tcx }

    fn visit_expr(&mut self, ex: &'tcx Expr<'tcx>) {
        self.reads.extend(ex.res_local_id().map(|local| (local, ex)));
        intravisit::walk_expr(self, ex);
        self.ends.insert(ex.hir_id, self.reads.len());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn handed_off<'tcx>(cx: &LateContext<'tcx>, produced: Ty<'tcx>) -> bool { produced.ty_adt_def().is_some_and(|adt| !adt.did().is_local()) && is_error(cx, produced) }

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass<'tcx> {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn sink<'tcx>(
            cx: &LateContext<'tcx>,
            pass: &mut Pass<'tcx>,
            visited: &mut SsoHashSet<(HirId, Rendering)>,
            source: Option<Ty<'tcx>>,
            (rendered, rendering): (&'tcx Expr<'tcx>, Rendering),
        ) -> Option<Sink> {
            fn asserted(cx: &LateContext<'_>, pass: &Pass<'_>, comparison: &Expr<'_>) -> bool {
                let entered = |expr: &Expr<'_>| first_node_macro_backtrace(cx, expr).any(|call| pass.assertions.contains(&call.def_id));
                let relaying = |expr: &Expr<'_>| macro_backtrace(expr.span).any(|call| pass.assertions.contains(&call.def_id) || call.def_id.is_diag_item(cx, sym::matches_macro));
                (pass.test_target || in_test(cx.tcx, comparison.hir_id))
                    && match comparison.kind {
                        ExprKind::Tup(_) => true,
                        _ if entered(comparison) => true,
                        ExprKind::Let(_) | ExprKind::Match(..) if !relaying(comparison) => false,
                        _ =>
                            cx.tcx.hir_parent_iter(comparison.hir_id).try_fold(comparison.hir_id, |child, (parent, node)| match node {
                                Node::Expr(expr) if entered(expr) => ControlFlow::Break(true),
                                Node::Expr(Expr {
                                    kind: ExprKind::Binary(BinOp { node: BinOpKind::And | BinOpKind::Or, .. }, ..) | ExprKind::Unary(UnOp::Not, _) | ExprKind::DropTemps(_) | ExprKind::Block(..),
                                    ..
                                }) => ControlFlow::Continue(parent),
                                Node::Expr(expr @ Expr { kind: ExprKind::Match(..) | ExprKind::AddrOf(..) | ExprKind::Tup(_), .. }) if relaying(expr) => ControlFlow::Continue(parent),
                                Node::Block(block) if block.expr.is_some_and(|tail| tail.hir_id == child) => ControlFlow::Continue(parent),
                                Node::Arm(arm) if arm.guard.is_some_and(|guard| guard.hir_id == child) => ControlFlow::Continue(parent),
                                _ => ControlFlow::Break(false),
                            }) == ControlFlow::Break(true),
                    }
            }

            fn consumed<'tcx>(
                cx: &LateContext<'tcx>,
                pass: &Pass<'tcx>,
                call: &'tcx Expr<'tcx>,
                position: usize,
                rendering: Rendering,
                source: Option<Ty<'tcx>>,
            ) -> Option<ControlFlow<Sink, (&'tcx Expr<'tcx>, Rendering)>> {
                let (callee, arguments) = fn_def_id_with_node_args(cx, call)?;
                let tcx = cx.tcx;
                let typeck = cx.typeck_results();
                let produced = typeck.expr_ty(call);
                let relayed = Some(ControlFlow::Continue((call, rendering)));
                let applied = match rendering {
                    Rendering::Produced(_) => rendering,
                    Rendering::Deferred(_) => Rendering::Produced(tcx.hir_enclosing_body_owner(call.hir_id)),
                };
                let built = |variant: DefId| match tcx.lang_items().from_def_id(variant) {
                    Some(LangItem::OptionSome | LangItem::ResultOk) => relayed,
                    Some(LangItem::ResultErr) if result_parts(cx, produced).is_some_and(|(_, error)| untyped_kind(cx, error).is_some()) => None,
                    _ => (!handed_off(cx, produced)).then_some(ControlFlow::Break(Sink::Stored)),
                };
                match (position, callee.opt_diag_name(cx)) {
                    _ if callee.is_lang_item(cx, LangItem::TryTraitBranch) => get_parent_expr_for_hir(cx, call.hir_id)
                        .filter(|parent| matches!(parent.kind, ExprKind::Match(_, _, MatchSource::TryDesugar(branch)) if branch == call.hir_id))
                        .map(|parent| ControlFlow::Continue((parent, rendering))),
                    _ if matches!(associated_trait(tcx, callee).opt_diag_name(cx), Some(sym::PartialEq | sym::PartialOrd | sym::Ord)) => Some(ControlFlow::Break(Sink::Compared)),
                    _ if let Some(&(positions, flow)) = pass.calls.get(&callee)
                        && positions.contains(&position) =>
                        Some(flow.map_continue(|()| (call, rendering))),
                    (1, _) if pass.applied.contains(&callee) => Some(ControlFlow::Continue((call, applied))),
                    (0, Some(sym::iterator_collect_fn))
                        if let ty::Adt(collection, args) = produced.kind()
                            && collection.is_diag_item(cx, sym::Vec)
                            && is_text(cx, args.type_at(0)) =>
                        Some(ControlFlow::Continue((call, applied))),
                    (0, _) if text_source(cx, typeck, call).is_some() => relayed,
                    (1, Some(sym::IteratorMap)) => relayed,
                    _ if let Some(source) = source
                        && pass.io_error.is_some_and(|error| produced.opt_def_id() == Some(error))
                        && impl_owner(tcx, callee) == Some(produced)
                        && !source.has_erased_regions()
                        && !source.has_escaping_bound_vars()
                        && let Some(&input) = signature(tcx, callee).inputs().get(position)
                        && let ty::Param(replaced) = input.kind()
                        && let substituted = tcx.mk_args_from_iter(arguments.iter().zip(0..).map(|(actual, index)| if index == replaced.index { source.into() } else { actual }))
                        && let owner = tcx.typeck_root_def_id_local(tcx.hir_enclosing_body_owner(call.hir_id))
                        && let param_env = tcx.param_env(owner)
                        && let known = tcx.assumed_wf_types(owner).iter().map(|&(held, _)| held).collect()
                        && test_region_obligations(tcx, owner, param_env, &known, |infcx| {
                            let obligations = ObligationCtxt::new(infcx);
                            let cause = ObligationCause::dummy();
                            obligations.register_obligations(
                                tcx.clauses_of(callee)
                                    .instantiate(tcx, substituted)
                                    .clauses
                                    .into_iter()
                                    .map(|clause| Obligation::new(tcx, cause.clone(), param_env, obligations.normalize(&cause, param_env, clause))),
                            );
                            obligations.evaluate_obligations_error_on_ambiguity().no_errors().ok_or(())
                        }) =>
                        Some(ControlFlow::Break(Sink::Source)),
                    _ if let Some(variant) = callee.ctor_parent(cx) => built(variant),
                    _ => {
                        let local = callee.as_local()?;
                        let body = tcx.hir_maybe_body_owned_by(local)?;
                        let constructor_typeck = tcx.typeck(local);
                        match constructed(constructor_typeck, peel_blocks(body.value)) {
                            Some((variant, mut fields)) => fields
                                .any(|(_, value)| {
                                    parameter(body, peel_blocks(peel_hir_expr_while(value, |part| text_source(cx, constructor_typeck, peel_blocks(part.peel_borrows()))).peel_borrows()))
                                        == Some(position)
                                })
                                .then(|| built(variant.def_id))?,
                            None => signature(tcx, callee).inputs().get(position).filter(|&&input| is_text(cx, input)).map(|_| ControlFlow::Break(Sink::Passed)),
                        }
                    }
                }
            }

            let typeck = cx.typeck_results();
            let literal = |pattern: &Pat<'_>| !pattern.walk_short(|part| !(matches!(part.kind, PatKind::Expr(_)) && is_text(cx, typeck.pat_ty(part))));
            let site = visited.insert((rendered.hir_id, rendering)).then(|| get_expr_use_site(cx.tcx, typeck, rendered.span.ctxt(), rendered))?;
            let flow = match (site.node, site.use_node(cx)) {
                (_, ExprUseNode::Field(field)) => get_parent_expr_for_hir(cx, field.hir_id).filter(|parent| !handed_off(cx, typeck.expr_ty(parent))).map(|_| ControlFlow::Break(Sink::Stored)),
                (_, ExprUseNode::Return(owner)) if let Node::Expr(closure) = cx.tcx.hir_node_by_def_id(owner.def_id) => {
                    let returned = match rendering {
                        Rendering::Produced(body) if body == owner.def_id => Rendering::Deferred(body.to_def_id()),
                        Rendering::Produced(_) | Rendering::Deferred(_) => rendering,
                    };
                    Some(ControlFlow::Continue(Either::Left((closure, returned))))
                }
                (_, ExprUseNode::Return(_)) => Some(ControlFlow::Break(Sink::Returned)),
                (_, ExprUseNode::LetStmt(&LetStmt { pat: &Pat { kind: PatKind::Binding(_, binding, _, None), .. }, init: Some(init), .. })) =>
                    Some(ControlFlow::Continue(Either::Right((binding, init.hir_id)))),
                (Node::Expr(&Expr { kind: ExprKind::Assign(target, value, _) | ExprKind::AssignOp(_, target, value), hir_id, .. }), _) if value.hir_id == site.child_id =>
                    Some(target.res_local_id().map_or(ControlFlow::Break(Sink::Stored), |binding| ControlFlow::Continue(Either::Right((binding, hir_id))))),
                (Node::Expr(Expr { kind: ExprKind::Binary(operator, ..), .. }), _) if operator.node.is_comparison() => Some(ControlFlow::Break(Sink::Compared)),
                (Node::Expr(Expr { kind: ExprKind::Match(scrutinee, arms, _), .. }), _) if scrutinee.hir_id == site.child_id && arms.iter().any(|arm| literal(arm.pat)) =>
                    Some(ControlFlow::Break(Sink::Compared)),
                (Node::Expr(Expr { kind: ExprKind::Let(binding), .. }), _) if binding.init.hir_id == site.child_id && literal(binding.pat) => Some(ControlFlow::Break(Sink::Compared)),
                (Node::Expr(Expr { kind: ExprKind::Tup(_), span, .. }), _) if macro_backtrace(*span).any(|call| pass.assertions.contains(&call.def_id)) => Some(ControlFlow::Break(Sink::Compared)),
                (Node::Expr(Expr { kind: ExprKind::Array(_) | ExprKind::Tup(_), .. }), _) => Some(ControlFlow::Break(Sink::Stored)),
                (Node::Expr(parent), ExprUseNode::Callee) => {
                    let called = match (rendering, typeck.expr_ty(rendered).peel_refs().kind()) {
                        (Rendering::Deferred(body), ty::Closure(callee, _) | ty::FnDef(callee, _)) if body == *callee => Rendering::Produced(cx.tcx.hir_enclosing_body_owner(parent.hir_id)),
                        (Rendering::Produced(_) | Rendering::Deferred(_), _) => rendering,
                    };
                    Some(ControlFlow::Continue(Either::Left((parent, called))))
                }
                (Node::Expr(parent), ExprUseNode::AddrOf(..)) => Some(ControlFlow::Continue(Either::Left((parent, rendering)))),
                (Node::Expr(parent), ExprUseNode::FnArg(_, position) | ExprUseNode::MethodArg(_, _, position)) =>
                    consumed(cx, pass, parent, position, rendering, source).map(|flow| flow.map_continue(Either::Left)),
                _ => None,
            }?;
            match flow {
                ControlFlow::Continue(Either::Left(next)) => sink(cx, pass, visited, source, next),
                ControlFlow::Continue(Either::Right((binding, written))) => {
                    let root = cx.tcx.typeck_root_def_id_local(cx.tcx.hir_enclosing_body_owner(written));
                    let uses = pass.uses.entry(root).or_insert_with(|| {
                        let mut uses = Uses { tcx: cx.tcx, ends: FxHashMap::default(), reads: Vec::new(), mutations: FxHashMap::default(), analyzed: FxHashSet::default() };
                        uses.visit_expr(cx.tcx.hir_body_owned_by(root).value);
                        uses
                    });
                    let owner = cx.tcx.hir_enclosing_body_owner(binding);
                    uses.analyzed.insert(owner).then_some(owner).into_iter().for_each(|owner| {
                        ExprUseVisitor::for_clippy(cx, owner, &mut *uses).walk_expr(cx.tcx.hir_body_owned_by(owner).value).into_ok();
                    });
                    let repeating = |(scope, node)| matches!(node, Node::Expr(Expr { kind: ExprKind::Loop(..), .. })) && !cx.tcx.hir_parent_id_iter(binding).contains(&scope);
                    let end = uses.ends[&written];
                    let stop = match uses.mutations.get(&binding) {
                        Some(_) if cx.tcx.hir_parent_iter(written).any(repeating) => end,
                        Some(sites) => sites.iter().map(|mutation| uses.ends[mutation]).filter(|&position| position > end).min().unwrap_or(uses.reads.len()),
                        None => uses.reads.len(),
                    };
                    (end..stop).find_map(|index| {
                        let (local, read) = pass.uses[&root].reads[index];
                        (local == binding).then(|| sink(cx, pass, visited, source, (read, rendering))).flatten()
                    })
                }
                ControlFlow::Break(found) => (matches!(rendering, Rendering::Produced(_))
                    && match found {
                        Sink::Compared => !matches!(site.node, Node::Expr(comparison) if asserted(cx, pass, comparison)),
                        Sink::Passed | Sink::Returned | Sink::Stored | Sink::Source => source.is_some(),
                    })
                .then_some(found),
            }
        }

        let typeck = cx.typeck_results();
        let rendered = match expr.kind {
            ExprKind::MethodCall(_, operand, [], _) | ExprKind::Call(_, [operand]) if fn_def_id(cx, expr).is_diag_item(cx, sym::to_string_method) && !expanded_externally(cx, expr.span) =>
                Some((expr.span, typeck.expr_ty(operand))),
            ExprKind::Path(_) if fn_item_value(cx, expr).is_diag_item(cx, sym::to_string_method) && !expanded_externally(cx, expr.span) =>
                typeck.expr_ty(expr).fn_sig(cx.tcx).skip_binder().inputs().first().map(|&input| (expr.span, input)),
            _ if let Some(call) = first_node_macro_backtrace(cx, expr).find(|call| call.def_id.is_diag_item(cx, sym::format_macro)).filter(|call| !expanded_externally(cx, call.span))
                && let Some(arguments) = self.format_args.get(cx, expr, call.expn) =>
                arguments
                    .template
                    .iter()
                    .filter_map(|piece| match piece {
                        FormatArgsPiece::Placeholder(placeholder) => find_format_arg_expr(expr, arguments.arguments.all_args().get(placeholder.argument.index.ok()?)?),
                        FormatArgsPiece::Literal(_) => None,
                    })
                    .map(|value| typeck.expr_ty(value))
                    .filter(|&operand| !is_text(cx, operand))
                    .find_or_first(|&operand| is_error(cx, operand))
                    .map(|operand| (call.span, operand)),
            _ => None,
        };
        if let Some((span, operand)) = rendered
            && let shown = pointee(cx, operand)
            && match shown.kind() {
                ty::Adt(_, held) if held.types().next().is_some() && held.types().all(|held| is_text(cx, held)) =>
                    cx.tcx.lang_items().eq_trait().is_none_or(|equal| implements_trait(cx, operand, equal, &[operand.into()])),
                _ => !is_text(cx, operand),
            }
            && let source = is_error(cx, operand).then_some(operand)
            && let rendering = fn_item_value(cx, expr).map_or_else(|| Rendering::Produced(cx.tcx.hir_enclosing_body_owner(expr.hir_id)), Rendering::Deferred)
            && let Some(sink) = sink(cx, self, &mut SsoHashSet::new(), source, (expr, rendering))
        {
            let help = match (sink, source) {
                (Sink::Compared, Some(_)) => "match the error's variant, `kind()`, or `downcast_ref` in place of its text".to_owned(),
                (Sink::Compared, None) => format!("compare or match `{shown}` in place of its text"),
                (Sink::Returned | Sink::Stored, _) => format!("hold `{shown}` as `#[source]` of a `thiserror` variant"),
                (Sink::Passed, _) => format!("pass `{shown}` itself and render it where a person reads it"),
                (Sink::Source, _) => format!("preserve `{shown}` as the constructor's typed source"),
            };
            let effect: &str = sink.into();
            let message = match source {
                Some(_) => format!("text of error `{shown}` is {effect}"),
                None => format!("text of `{shown}` is {effect}"),
            };
            emit(cx, STRINGIFIED_ERROR, expr.hir_id, span, message, |diag| {
                diag.help(help);
                self.renderings.record(cx, expr.hir_id);
            });
        }
    }

    fn check_body_post(&mut self, cx: &LateContext<'tcx>, body: &Body<'tcx>) { self.uses.remove(&cx.tcx.hir_body_owner_def_id(body.id())); }
}
