use core::iter;
use core::mem::{self, Discriminant};
use core::ops::ControlFlow;

use clippy_utils::higher::{ForLoop, Range, RangeTy, While};
use clippy_utils::paths::{PathNS, lookup_path};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::{snippet, walk_span_to_context};
use clippy_utils::sugg::{Sugg, make_binop};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{eq_expr_value, fn_def_id, get_parent_expr, last_path_segment, peel_hir_expr_while, sym};
use itertools::Itertools as _;
use rustc_ast::{AssignOpKind, BinOpKind, BorrowKind, LitKind, Mutability, RangeLimits, UnOp};
use rustc_ast_pretty::pprust;
use rustc_data_structures::fx::FxHashMap;
use rustc_data_structures::smallvec::SmallVec;
use rustc_errors::{Applicability, FatalError};
use rustc_hir::def_id::DefId;
use rustc_hir::{Block, Expr, ExprKind, LetStmt, LoopSource, MatchSource, Node, Pat, PatKind, PrimTy, Stmt, StmtKind};
use rustc_lint::{LateContext, Lint, std_or_core};
use rustc_middle::ty::TyCtxt;
use rustc_middle::ty::adjustment::{Adjust, Adjustment};
use rustc_middle::ty::fast_reject::{SimplifiedType, TreatParams, simplify_type};
use rustc_parse::lexer::StripTokens;
use rustc_parse::{new_parser_from_source_str, unwrap_or_emit_fatal};
use rustc_span::{FileName, Symbol, SyntaxContext, kw};

use crate::bodies::{fn_item_value, repeatable};
use crate::definitions::{impl_owner, path};
use crate::gate::Gate;
use crate::origins::expanded_externally;
use crate::report::{emit, suggest};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Kind {
    Call(DefId),
    Item(DefId),
    Integer(u128),
    Flag(bool),
    Borrow(Mutability),
    Unary(Discriminant<UnOp>),
    Binary(Discriminant<BinOpKind>),
    Assign,
    Update(Discriminant<AssignOpKind>),
    Range { started: bool },
    Try,
    While,
    Loop,
    For,
    If,
    Break,
}

#[derive(strum::EnumTryAs)]
enum Shape {
    Hole(usize),
    Node(Kind, Vec<Self>),
}

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Rewrite {
    pub(crate) lint: &'static Lint,
    pub(crate) message: &'static str,
    pub(crate) holes: &'static [(&'static str, &'static [&'static str])],
    pub(crate) before: &'static [&'static str],
    pub(crate) after: &'static str,
    pub(crate) when: Option<for<'tcx> fn(&LateContext<'tcx>, &'tcx Expr<'tcx>, &[&'tcx Expr<'tcx>]) -> bool>,
}

struct Form {
    rewrite: &'static Rewrite,
    types: Vec<Option<SimplifiedType>>,
    repeated: Vec<usize>,
    unit: bool,
    shape: Shape,
    after: Box<rustc_ast::Expr>,
    called: Option<DefId>,
    gate: Gate,
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct Templates {
    forms: FxHashMap<Kind, Vec<Form>>,
    copies: FxHashMap<DefId, DefId>,
}

impl Templates {
    pub(crate) fn new(tcx: TyCtxt<'_>, msrv: Option<rustc_attr_ir::RustcVersion>, rewrites: &'static [Rewrite]) -> Self {
        fn holes(shape: &Shape) -> Vec<usize> {
            match shape {
                &Shape::Hole(hole) => vec![hole],
                Shape::Node(_, parts) => parts.iter().flat_map(holes).collect(),
            }
        }

        rewrites
            .iter()
            .flat_map(|rewrite| iter::repeat_n(rewrite, rewrite.holes.iter().map(|(_, types)| types.len()).max().unwrap_or(1).max(1)).enumerate())
            .flat_map(|(variant, rewrite)| rewrite.before.iter().map(move |before| (rewrite, variant, before)))
            .filter_map(|(rewrite, variant, before)| {
                let types = rewrite
                    .holes
                    .iter()
                    .map(|(_, types)| match types.get(variant).or_else(|| types.first()).map(|&named| (named, PrimTy::from_name(Symbol::intern(named)))) {
                        None => Some(None),
                        Some((_, Some(PrimTy::Int(width)))) => Some(Some(SimplifiedType::Int(width))),
                        Some((_, Some(PrimTy::Uint(width)))) => Some(Some(SimplifiedType::Uint(width))),
                        Some((_, Some(PrimTy::Float(width)))) => Some(Some(SimplifiedType::Float(width))),
                        Some((_, Some(PrimTy::Str))) => Some(Some(SimplifiedType::Str)),
                        Some((_, Some(PrimTy::Bool))) => Some(Some(SimplifiedType::Bool)),
                        Some((_, Some(PrimTy::Char))) => Some(Some(SimplifiedType::Char)),
                        Some((named, None)) => path(tcx, PathNS::Type, named).map(SimplifiedType::Adt).map(Some),
                    })
                    .collect::<Option<Vec<_>>>()?;
                Some((rewrite, before, types))
            })
            .map(|(rewrite, before, types)| {
                let [after, before] = [rewrite.after, before].map(|form| {
                    unwrap_or_emit_fatal(new_parser_from_source_str(&tcx.sess.psess, FileName::anon_source_code(form), form.to_owned(), StripTokens::Nothing)).parse_expr().unwrap_or_else(|refused| {
                        refused.emit();
                        FatalError.raise()
                    })
                });
                (rewrite, types, after, before)
            })
            .fold(Self::default(), |mut templates, (rewrite, types, after, before)| {
                let mut compiler = Compiler { tcx, holes: rewrite.holes, types, called: None, copies: &mut templates.copies };
                let entry: Option<(Kind, Form)> = try {
                    let (written, _) = compiler.shape(&after)?;
                    let called = compiler.called;
                    let (shape, _) = compiler.shape(&before)?;
                    let (&head, _) = shape.try_as_node_ref()?;
                    let gate = called.map_or(Gate::Open, |called| Gate::item(tcx, msrv, Some(called)));
                    gate.open().then_some(())?;
                    (head, Form {
                        rewrite,
                        types: compiler.types,
                        repeated: holes(&shape).into_iter().duplicates().collect(),
                        unit: matches!(written, Shape::Node(Kind::Call(item), _) if tcx.fn_sig(item).skip_binder().skip_binder().output().is_unit()),
                        shape,
                        after,
                        called,
                        gate,
                    })
                };
                entry.into_iter().for_each(|(head, form)| templates.forms.entry(head).or_default().push(form));
                templates
            })
    }

    pub(crate) fn check<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn bind<'tcx>(
            templates: &Templates,
            cx: &LateContext<'tcx>,
            types: &[Option<SimplifiedType>],
            whole: &Shape,
            parts: &[&'tcx Expr<'tcx>],
            bound: &mut [Option<&'tcx Expr<'tcx>>],
        ) -> Option<()> {
            let (_, shapes) = whole.try_as_node_ref()?;
            (shapes.len() == parts.len()).then_some(())?;
            let effects = parts.iter().map(|&part| {
                peel_hir_expr_while(part, |expr| match expr.kind {
                    ExprKind::DropTemps(inner) => Some(inner),
                    ExprKind::Block(block, _) => statements(block)?.into_iter().exactly_one().ok(),
                    ExprKind::Call(_, [dropped]) if fn_def_id(cx, expr).is_diag_item(cx, sym::mem_drop) => Some(dropped),
                    _ => None,
                })
            });
            iter::zip(shapes, iter::zip(parts, effects)).try_for_each(|(shape, (&part, effect))| match shape {
                &Shape::Hole(hole) => {
                    let fits = types[hole].is_none_or(|held| simplify_type(cx.tcx, cx.typeck_results().expr_ty_adjusted(part).peel_refs(), TreatParams::AsRigid) == Some(held));
                    let repeats = bound[hole].is_none_or(|earlier| eq_expr_value(cx, earlier.span.ctxt(), earlier.peel_borrows(), part.peel_borrows()));
                    (fits && repeats).then(|| _ = bound[hole].get_or_insert(part))
                }
                Shape::Node(expected, _) => {
                    let (_, inner) = templates.node(cx, effect).filter(|(kind, _)| kind == expected)?;
                    bind(templates, cx, types, shape, &inner, bound)
                }
            })
        }

        fn render(site: &mut Site<'_, '_>, form: &rustc_ast::Expr, operand: bool) -> Option<Sugg<'static>> {
            match &form.kind {
                rustc_ast::ExprKind::Path(None, named) => site.hole(named.as_single_argless_ident()?.as_str()),
                rustc_ast::ExprKind::AddrOf(_, mutability, part)
                    if let rustc_ast::ExprKind::Path(None, path) = &part.kind
                        && let Some(ident) = path.as_single_argless_ident()
                        && let Some(hole) = site.form.rewrite.holes.iter().position(|&(hole, _)| ident.as_str() == hole) =>
                {
                    let (typeck, held) = (site.cx.typeck_results(), site.holes[hole]);
                    let target = typeck.expr_ty_adjusted(held);
                    let borrow = |written: Sugg<'static>| if mutability.is_mut() { written.mut_addr() } else { written.addr() };
                    let adjusted = |written: Sugg<'static>, adjustment: &Adjustment<'_>| match adjustment.kind {
                        Adjust::Deref(_) => written.deref(),
                        Adjust::Borrow(_) => borrow(written),
                        _ => written,
                    };
                    Some(match (operand, typeck.expr_ty(held) == target) {
                        (false, _) => {
                            let place = held.peel_borrows();
                            let written = site.written(place);
                            if typeck.expr_ty(place).is_ref() { written } else { borrow(written) }
                        }
                        (true, true) => site.written(held),
                        (true, false) => typeck.expr_adjustments(held).iter().take_while_inclusive(|step| step.target != target).fold(site.written(held), adjusted),
                    })
                }
                rustc_ast::ExprKind::Binary(operator, left, right) => Some(make_binop(operator.node, &render(site, left, true)?, &render(site, right, true)?)),
                rustc_ast::ExprKind::MethodCall(call) => {
                    let (receiver, arguments) = (render(site, &call.receiver, true)?.maybe_paren(), call.args.iter().map(|argument| render(site, argument, false)).collect::<Option<Vec<_>>>()?);
                    Some(Sugg::NonParen(format!("{receiver}.{}({})", call.seg.ident, arguments.iter().format(", ")).into()))
                }
                rustc_ast::ExprKind::Try(part) => Some(Sugg::NonParen(format!("{}?", render(site, part, true)?.maybe_paren()).into())),
                rustc_ast::ExprKind::Call(callee, arguments) => {
                    let arguments = arguments.iter().map(|argument| render(site, argument, false)).collect::<Option<Vec<_>>>()?;
                    let (tcx, item, text) = (site.cx.tcx, site.form.called?, pprust::expr_to_string(callee));
                    let parent = |member| impl_owner(tcx, member).opt_def_id().unwrap_or_else(|| tcx.parent(member));
                    let qualifier = for_each_expr_without_closures(site.expr, |part| match part.kind {
                        ExprKind::Call(Expr { kind: ExprKind::Path(path), span, .. }, _)
                            if span.ctxt() == site.ctxt
                                && let last = last_path_segment(path)
                                && last.ident.span.lo() > span.lo()
                                && fn_def_id(site.cx, part).map(parent) == Some(parent(item)) =>
                            ControlFlow::Break(span.with_hi(last.ident.span.lo())),
                        _ => ControlFlow::Continue(()),
                    });
                    let function = match qualifier {
                        Some(qualifier) => Some(format!("{}{}", snippet(site.cx, qualifier, ".."), tcx.item_name(item))),
                        None if text.starts_with("::") => (std_or_core(site.cx) == Some("std")).then_some(text),
                        None => text.starts_with('<').then_some(text),
                    }?;
                    Some(Sugg::NonParen(format!("{function}({})", arguments.iter().format(", ")).into()))
                }
                _ => None,
            }
        }

        let typeck = cx.typeck_results();
        let span = if expr.span.desugaring_kind().is_some() { expr.span.ctxt().outer_expn_data().call_site } else { expr.span };
        let looped = matches!(expr.kind, ExprKind::Loop(..) | ExprKind::DropTemps(_));
        let terminator = |unit: bool| match cx.tcx.parent_hir_node(expr.hir_id) {
            Node::Stmt(Stmt { kind: StmtKind::Semi(_), .. }) => Some(""),
            Node::Stmt(_) | Node::Block(_) if looped => Some(";"),
            _ => (!looped && (!unit || typeck.expr_ty(expr).is_unit())).then_some(""),
        };
        let found = self
            .node(cx, expr)
            .and_then(|(kind, parts)| Some((self.forms.get(&kind)?, parts)))
            .into_iter()
            .flat_map(|(forms, parts)| forms.iter().map(move |form| (form, parts.clone())))
            .filter_map(|(form, parts)| {
                let suffix = terminator(form.unit)?;
                let mut bound = iter::repeat_n(None, form.types.len()).collect::<SmallVec<[_; 3]>>();
                bind(self, cx, &form.types, &form.shape, &parts, &mut bound)?;
                Some((form, suffix, bound))
            })
            .find(|(form, _, bound)| {
                let held = bound.iter().enumerate().filter_map(|(hole, held)| Some((hole, held.as_ref()?.peel_borrows())));
                form.repeated.is_empty()
                    || held.clone().all(|(_, held)| repeatable(cx, held) && !typeck.expr_ty(held).peel_refs().has_significant_drop(cx.tcx, cx.typing_env()))
                        && held
                            .cartesian_product(form.repeated.iter().copied())
                            .filter(|&((hole, _), repeated)| repeated != hole)
                            .filter_map(|((_, held), repeated)| Some((held, bound[repeated]?)))
                            .all(|(held, repeated)| {
                                for_each_expr_without_closures(held, |part| {
                                    (!eq_expr_value(cx, repeated.span.ctxt(), repeated.peel_borrows(), part)).then_some(()).map_or(ControlFlow::Break(()), ControlFlow::Continue)
                                })
                                .is_none()
                            })
            })
            .filter(|_| !expanded_externally(cx, span));
        if let Some((form, suffix, bound)) = found
            && let holes = bound.into_iter().flatten().collect::<Vec<_>>()
            && form.rewrite.when.is_none_or(|when| when(cx, expr, &holes))
        {
            let mut site = Site { cx, form, expr, holes: &holes, ctxt: span.ctxt(), applicability: form.gate.applicability() };
            let message = form
                .rewrite
                .message
                .split(['{', '}'])
                .enumerate()
                .map(|(index, text)| (index % 2 == 1).then(|| site.hole(text)).flatten().map_or_else(|| text.to_owned(), |hole| hole.to_string()))
                .join("");
            let operand = get_parent_expr(cx, expr).is_some_and(|parent| match parent.kind {
                ExprKind::MethodCall(_, receiver, ..) | ExprKind::Field(receiver, _) | ExprKind::Index(receiver, ..) => receiver.hir_id == expr.hir_id,
                ExprKind::Unary(..) | ExprKind::AddrOf(..) | ExprKind::Cast(..) | ExprKind::Binary(..) => true,
                _ => false,
            });
            let replacement = render(&mut site, &form.after, false).map(|after| if operand { after.maybe_paren() } else { after });
            let help = format!("write `{}`{}", form.rewrite.after, form.gate);
            emit(cx, form.rewrite.lint, expr.hir_id, span, message, |diag| match replacement {
                Some(after) => suggest(cx, expr.hir_id, diag, span, help, format!("{after}{suffix}"), site.applicability),
                None => {
                    diag.help(help);
                }
            });
        }
    }

    fn canonical(&self, item: DefId) -> DefId { self.copies.get(&item).copied().unwrap_or(item) }

    fn node<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(Kind, SmallVec<[&'tcx Expr<'tcx>; 4]>)> {
        let flat = |first, block| Some(iter::once(first).chain(statements(block)?).collect());
        match expr.kind {
            ExprKind::MethodCall(_, receiver, arguments, _) => fn_def_id(cx, expr).map(|called| (Kind::Call(self.canonical(called)), iter::once(receiver).chain(arguments).collect())),
            ExprKind::Call(_, arguments) => fn_def_id(cx, expr).map(|called| (Kind::Call(self.canonical(called)), arguments.iter().collect())),
            ExprKind::Path(_) => fn_item_value(cx, expr).map(|named| (Kind::Item(self.canonical(named)), SmallVec::new())),
            ExprKind::Lit(literal) => match literal.node {
                LitKind::Bool(value) => Some((Kind::Flag(value), SmallVec::new())),
                LitKind::Int(value, _) => Some((Kind::Integer(value.get()), SmallVec::new())),
                _ => None,
            },
            ExprKind::AddrOf(BorrowKind::Ref, mutability, part) => Some((Kind::Borrow(mutability), iter::once(part).collect())),
            ExprKind::Unary(operator, part) => Some((Kind::Unary(mem::discriminant(&operator)), iter::once(part).collect())),
            ExprKind::Binary(operator, left, right) => {
                let (kind, operands) = ordered(operator.node, left, right);
                Some((kind, operands.into_iter().collect()))
            }
            ExprKind::Assign(place, value, _) => Some((Kind::Assign, [place, value].into_iter().collect())),
            ExprKind::AssignOp(operator, place, value) => Some((Kind::Update(mem::discriminant(&operator.node)), [place, value].into_iter().collect())),
            ExprKind::Struct(..) => match Range::hir(cx, expr)? {
                Range { ty: RangeTy::OpsRange | RangeTy::OpsTo, start, end: Some(end), .. } => Some((Kind::Range { started: start.is_some() }, iter::chain(start, [end]).collect())),
                _ => None,
            },
            ExprKind::Match(Expr { kind: ExprKind::Call(_, [tried]), .. }, _, MatchSource::TryDesugar(_)) => Some((Kind::Try, iter::once(tried).collect())),
            ExprKind::If(condition, Expr { kind: ExprKind::Block(then, _), .. }, None) => Some((Kind::If, flat(condition.peel_drop_temps(), then)?)),
            ExprKind::Loop(body, _, LoopSource::Loop, _) if body.expr.is_some() || !body.stmts.is_empty() => Some((Kind::Loop, statements(body)?)),
            ExprKind::Loop(..) => While::hir(expr).and_then(|While { condition, body, .. }| match body.kind {
                ExprKind::Block(body, _) => Some((Kind::While, flat(condition.peel_drop_temps(), body)?)),
                _ => None,
            }),
            ExprKind::DropTemps(_) => ForLoop::hir(expr).and_then(|looped| match (looped.pat.kind, looped.body.kind) {
                (PatKind::Wild, ExprKind::Block(body, _)) => Some((Kind::For, flat(looped.arg, body)?)),
                _ => None,
            }),
            ExprKind::Break(destination, None) => cx
                .tcx
                .hir_parent_iter(expr.hir_id)
                .find_map(|(node, parent)| matches!(parent, Node::Expr(Expr { kind: ExprKind::Loop(..), .. })).then_some(node))
                .filter(|&looped| destination.target_id == Ok(looped))
                .map(|_| (Kind::Break, SmallVec::new())),
            _ => None,
        }
    }
}

struct Site<'site, 'tcx> {
    cx: &'site LateContext<'tcx>,
    form: &'site Form,
    expr: &'tcx Expr<'tcx>,
    holes: &'site [&'tcx Expr<'tcx>],
    ctxt: SyntaxContext,
    applicability: Applicability,
}

impl Site<'_, '_> {
    fn hole(&mut self, named: &str) -> Option<Sugg<'static>> {
        let hole = self.form.rewrite.holes.iter().position(|&(hole, _)| hole == named)?;
        Some(self.written(self.holes[hole].peel_borrows()))
    }

    fn written(&mut self, expr: &Expr<'_>) -> Sugg<'static> {
        let ctxt = walk_span_to_context(expr.span, self.ctxt).map_or_else(|| expr.span.ctxt(), |_| self.ctxt);
        Sugg::hir_with_context(self.cx, expr, ctxt, "..", &mut self.applicability)
    }
}

struct Compiler<'compiler, 'tcx> {
    tcx: TyCtxt<'tcx>,
    holes: &'static [(&'static str, &'static [&'static str])],
    types: Vec<Option<SimplifiedType>>,
    called: Option<DefId>,
    copies: &'compiler mut FxHashMap<DefId, DefId>,
}

impl Compiler<'_, '_> {
    fn named(&mut self, written: &rustc_ast::Expr) -> Option<DefId> {
        let (qualified, path) = match &written.kind {
            rustc_ast::ExprKind::Path(qualified, path) => Some((qualified.as_deref(), path)),
            _ => None,
        }?;
        let owner = match qualified {
            Some(qualified)
                if let rustc_ast::TyKind::Path(None, owner) = &qualified.ty.kind
                    && qualified.position == 0 =>
                Some(Some(owner.segments.iter())),
            Some(_) => None,
            None => Some(None),
        }?;
        let segments = owner.into_iter().flatten().chain(&path.segments).map(|segment| segment.ident.name).filter(|&name| name != kw::PathRoot).collect::<SmallVec<[_; 4]>>();
        let found = lookup_path(self.tcx, PathNS::Value, &segments);
        let (&first, copies) = found.split_first()?;
        self.copies.extend(copies.iter().map(|&copy| (copy, first)));
        Some(first)
    }

    fn call<'form>(&mut self, called: DefId, receiver: Option<Shape>, arguments: impl IntoIterator<Item = &'form Box<rustc_ast::Expr>>) -> Option<(Shape, Option<SimplifiedType>)> {
        let parts = receiver.into_iter().map(Some).chain(arguments.into_iter().map(|argument| Some(self.shape(argument)?.0))).collect::<Option<_>>()?;
        self.called = Some(called);
        Some((Shape::Node(Kind::Call(called), parts), simplify_type(self.tcx, self.tcx.fn_sig(called).skip_binder().skip_binder().output().peel_refs(), TreatParams::AsRigid)))
    }

    fn nodes<'form>(&mut self, kind: Kind, parts: impl IntoIterator<Item = &'form rustc_ast::Expr>) -> Option<Shape> {
        Some(Shape::Node(kind, parts.into_iter().map(|part| Some(self.shape(part)?.0)).collect::<Option<_>>()?))
    }

    fn shape(&mut self, form: &rustc_ast::Expr) -> Option<(Shape, Option<SimplifiedType>)> {
        fn run(block: &rustc_ast::Block) -> impl Iterator<Item = &rustc_ast::Expr> {
            block.stmts.iter().filter_map(|statement| match &statement.kind {
                rustc_ast::StmtKind::Expr(part) | rustc_ast::StmtKind::Semi(part) => Some(&**part),
                _ => None,
            })
        }

        let untyped = |shape| (shape, None);
        match &form.kind {
            rustc_ast::ExprKind::Paren(inner) => self.shape(inner),
            rustc_ast::ExprKind::Path(qualified, written) =>
                match written.as_single_argless_ident().filter(|_| qualified.is_none()).and_then(|ident| self.holes.iter().position(|&(hole, _)| ident.as_str() == hole)) {
                    Some(hole) => Some((Shape::Hole(hole), self.types[hole])),
                    None => self.named(form).map(|item| untyped(Shape::Node(Kind::Item(item), Vec::new()))),
                },
            rustc_ast::ExprKind::Call(callee, arguments) => {
                let item = self.named(callee)?;
                self.call(item, None, arguments)
            }
            rustc_ast::ExprKind::MethodCall(call) => {
                let (receiver, held) = self.shape(&call.receiver)?;
                let inherent = held.into_iter().flat_map(|held| iter::chain(self.tcx.incoherent_impls(held), held.def().into_iter().flat_map(|owner| self.tcx.inherent_impls(owner)))).copied();
                let traits = [sym::Iterator, sym::ToString, sym::ToOwned, sym::Into].into_iter().filter_map(|implemented| self.tcx.get_diagnostic_item(implemented));
                let called = iter::chain(inherent, traits).find_map(|owner| self.tcx.associated_items(owner).filter_by_name_unhygienic(call.seg.ident.name).next())?.def_id;
                self.call(called, Some(receiver), &call.args)
            }
            rustc_ast::ExprKind::Lit(literal) => match LitKind::from_token_lit(*literal).ok()? {
                LitKind::Bool(value) => Some(Kind::Flag(value)),
                LitKind::Int(value, _) => Some(Kind::Integer(value.get())),
                _ => None,
            }
            .map(|kind| untyped(Shape::Node(kind, Vec::new()))),
            rustc_ast::ExprKind::AddrOf(_, mutability, part) => self.nodes(Kind::Borrow(*mutability), [&**part]).map(untyped),
            rustc_ast::ExprKind::Unary(operator, part) => self.nodes(Kind::Unary(mem::discriminant(operator)), [&**part]).map(untyped),
            rustc_ast::ExprKind::Binary(operator, left, right) => {
                let (kind, operands) = ordered(operator.node, &**left, &**right);
                self.nodes(kind, operands).map(untyped)
            }
            rustc_ast::ExprKind::Assign(place, value, _) => self.nodes(Kind::Assign, [&**place, &**value]).map(untyped),
            rustc_ast::ExprKind::AssignOp(operator, place, value) => self.nodes(Kind::Update(mem::discriminant(&operator.node)), [&**place, &**value]).map(untyped),
            rustc_ast::ExprKind::Range(start, Some(end), RangeLimits::HalfOpen) => self.nodes(Kind::Range { started: start.is_some() }, iter::chain(start, [end]).map(|bound| &**bound)).map(untyped),
            rustc_ast::ExprKind::Try(part) => self.nodes(Kind::Try, [&**part]).map(untyped),
            rustc_ast::ExprKind::While(condition, body, _) => self.nodes(Kind::While, iter::once(&**condition).chain(run(body))).map(untyped),
            rustc_ast::ExprKind::ForLoop(looped) => self.nodes(Kind::For, iter::once(&*looped.iter).chain(run(&looped.body))).map(untyped),
            rustc_ast::ExprKind::If(condition, then, None) => self.nodes(Kind::If, iter::once(&**condition).chain(run(then))).map(untyped),
            rustc_ast::ExprKind::Loop(body, ..) => self.nodes(Kind::Loop, run(body)).map(untyped),
            rustc_ast::ExprKind::Break(None, None) => Some(untyped(Shape::Node(Kind::Break, Vec::new()))),
            _ => None,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn ordered<T>(operator: BinOpKind, left: T, right: T) -> (Kind, [T; 2]) {
    let (operator, operands) = match operator {
        BinOpKind::Lt => (BinOpKind::Gt, [right, left]),
        BinOpKind::Ge => (BinOpKind::Le, [right, left]),
        _ => (operator, [left, right]),
    };
    (Kind::Binary(mem::discriminant(&operator)), operands)
}

fn statements<'tcx>(block: &Block<'tcx>) -> Option<SmallVec<[&'tcx Expr<'tcx>; 4]>> {
    block
        .stmts
        .iter()
        .map(|statement| match statement.kind {
            StmtKind::Semi(effect) | StmtKind::Expr(effect) | StmtKind::Let(&LetStmt { pat: &Pat { kind: PatKind::Wild, .. }, init: Some(effect), els: None, .. }) => Some(effect),
            StmtKind::Let(_) | StmtKind::Item(_) => None,
        })
        .chain(block.expr.map(Some))
        .collect()
}
