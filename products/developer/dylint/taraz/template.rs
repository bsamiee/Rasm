use core::mem::{self, Discriminant};
use core::ops::ControlFlow;
use core::{array, iter};

use clippy_utils::higher::{ForLoop, Range, RangeTy, While};
use clippy_utils::paths::{PathNS, lookup_path_str};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::source::snippet;
use clippy_utils::sugg::{Sugg, make_binop};
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{eq_expr_value, fn_def_id, get_parent_expr, peel_hir_expr_while, sym};
use itertools::Itertools as _;
use rustc_ast::{self as ast, AssignOpKind, BinOpKind, BorrowKind, LitKind, Mutability, RangeLimits, UnOp};
use rustc_ast_pretty::pprust;
use rustc_data_structures::fx::FxHashMap;
use rustc_data_structures::smallvec::SmallVec;
use rustc_errors::Applicability;
use rustc_hir::def_id::DefId;
use rustc_hir::{Block, Expr, ExprKind, LetStmt, LoopSource, MatchSource, Node, Pat, PatKind, PrimTy, QPath, Stmt, StmtKind};
use rustc_lint::{LateContext, Lint, std_or_core};
use rustc_middle::ty::TyCtxt;
use rustc_middle::ty::adjustment::Adjust;
use rustc_middle::ty::fast_reject::{SimplifiedType, TreatParams, simplify_type};
use rustc_parse::lexer::StripTokens;
use rustc_parse::new_parser_from_source_str;
use rustc_span::{FileName, Span, Symbol, SyntaxContext};

use crate::{Gate, Shared, emit, expanded_externally, fn_item_value, impl_owner, path, repeatable, suggest};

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

enum Shape {
    Hole(usize),
    Node(Kind, Vec<Self>),
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOLES: usize = 3;

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Rewrite {
    pub(crate) lint: &'static Lint,
    pub(crate) message: &'static str,
    pub(crate) holes: &'static [(&'static str, &'static [&'static str])],
    pub(crate) before: &'static [&'static str],
    pub(crate) after: &'static str,
    pub(crate) when: &'static [for<'tcx> fn(&LateContext<'tcx>, &'tcx Expr<'tcx>, &[&'tcx Expr<'tcx>]) -> bool],
}

struct Form {
    rewrite: &'static Rewrite,
    types: Vec<Option<SimplifiedType>>,
    repeated: Vec<usize>,
    unit: bool,
    shape: Shape,
    after: Box<ast::Expr>,
    called: Option<DefId>,
    gate: Gate,
}

impl Shape {
    fn holes(&self) -> Vec<usize> {
        match self {
            &Self::Hole(hole) => vec![hole],
            Self::Node(_, parts) => parts.iter().flat_map(Self::holes).collect(),
        }
    }

    fn called(&self) -> Option<DefId> {
        match self {
            &Self::Node(Kind::Call(called), _) => Some(called),
            Self::Node(_, parts) => parts.iter().find_map(Self::called),
            Self::Hole(_) => None,
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Default)]
pub(crate) struct Templates {
    forms: FxHashMap<Kind, Vec<Form>>,
    copies: FxHashMap<DefId, DefId>,
}

impl Templates {
    pub(crate) fn new(tcx: TyCtxt<'_>, shared: &Shared, rewrites: &'static [Rewrite]) -> Self {
        rewrites
            .iter()
            .flat_map(|rewrite| {
                let variants = rewrite.holes.iter().map(|(_, types)| types.len()).max().unwrap_or(1).max(1);
                iter::repeat_n(rewrite, variants).enumerate().flat_map(|(variant, rewrite)| rewrite.before.iter().map(move |before| (rewrite, variant, before)))
            })
            .fold(Self::default(), |mut templates, (rewrite, variant, before)| {
                let mut compiler = Compiler { tcx, holes: rewrite.holes, types: Vec::new(), copies: &mut templates.copies };
                if let Some(form) = compiler.form(shared, rewrite, variant, before)
                    && let Shape::Node(head, _) = form.shape
                {
                    templates.forms.entry(head).or_default().push(form);
                }
                templates
            })
    }

    pub(crate) fn check<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        if let Some((kind, parts)) = self.node(cx, expr)
            && let Some(forms) = self.forms.get(&kind)
            && let span = written(expr.span)
            && let Some((form, terminator, bound)) = forms.iter().find_map(|form| {
                let terminator = form.terminator(cx, kind, expr)?;
                let bound = self.parts(cx, form, span.ctxt(), &form.shape, &parts, [None; HOLES])?;
                (form.sound(cx, span.ctxt(), &bound) && !expanded_externally(cx, span)).then_some((form, terminator, bound))
            })
            && let holes = bound.into_iter().flatten().collect::<Vec<_>>()
            && form.rewrite.when.iter().all(|when| when(cx, expr, &holes))
        {
            let mut site = Site {
                cx,
                form,
                expr,
                holes: &holes,
                ctxt: span.ctxt(),
                applicability: if matches!(form.gate, Gate::Feature(_)) { Applicability::MaybeIncorrect } else { Applicability::MachineApplicable },
            };
            let message = form
                .rewrite
                .message
                .split(['{', '}'])
                .enumerate()
                .map(|(index, text)| if index % 2 == 0 { text.to_owned() } else { site.hole(text).map_or_else(|| text.to_owned(), |hole| hole.to_string()) })
                .join("");
            let replacement = site.render(&form.after, false);
            let help = format!("write `{}`{}", form.rewrite.after, form.gate);
            emit(cx, form.rewrite.lint, expr.hir_id, span, message, |diag| match replacement {
                Some(after) => {
                    let after = if operand(cx, expr) { after.maybe_paren() } else { after };
                    suggest(cx, expr.hir_id, diag, span, help, format!("{after}{terminator}"), site.applicability);
                }
                None => _ = diag.help(help),
            });
        }
    }

    fn canonical(&self, item: DefId) -> DefId { self.copies.get(&item).copied().unwrap_or(item) }

    fn node<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> Option<(Kind, SmallVec<[&'tcx Expr<'tcx>; 4]>)> {
        let flat = |first, block| Some(iter::once(first).chain(statements(block)?).collect());
        match expr.kind {
            ExprKind::MethodCall(_, receiver, arguments, _) => fn_def_id(cx, expr).map(|called| (Kind::Call(self.canonical(called)), iter::once(receiver).chain(arguments).collect())),
            ExprKind::Call(_, arguments) => fn_def_id(cx, expr).map(|called| (Kind::Call(self.canonical(called)), arguments.iter().collect())),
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
                Range { ty: RangeTy::OpsRange | RangeTy::OpsTo, start, end: Some(end), .. } => Some((Kind::Range { started: start.is_some() }, start.into_iter().chain([end]).collect())),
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

    fn parts<'tcx>(
        &self,
        cx: &LateContext<'tcx>,
        form: &Form,
        ctxt: SyntaxContext,
        shape: &Shape,
        parts: &[&'tcx Expr<'tcx>],
        bound: [Option<&'tcx Expr<'tcx>>; HOLES],
    ) -> Option<[Option<&'tcx Expr<'tcx>>; HOLES]> {
        match shape {
            Shape::Node(_, shapes) if shapes.len() == parts.len() => iter::zip(shapes, parts).try_fold(bound, |held, (inner, part)| self.matched(cx, form, ctxt, inner, part, held)),
            _ => None,
        }
    }

    fn matched<'tcx>(
        &self,
        cx: &LateContext<'tcx>,
        form: &Form,
        ctxt: SyntaxContext,
        shape: &Shape,
        expr: &'tcx Expr<'tcx>,
        bound: [Option<&'tcx Expr<'tcx>>; HOLES],
    ) -> Option<[Option<&'tcx Expr<'tcx>>; HOLES]> {
        match shape {
            &Shape::Hole(hole) => {
                let typed = form.types[hole].is_none_or(|held| simplify_type(cx.tcx, cx.typeck_results().expr_ty_adjusted(expr).peel_refs(), TreatParams::AsRigid) == Some(held));
                let repeats = bound[hole].is_none_or(|earlier| eq_expr_value(cx, ctxt, earlier.peel_borrows(), expr.peel_borrows()));
                (typed && repeats).then(|| array::from_fn(|slot| if slot == hole { bound[slot].or(Some(expr)) } else { bound[slot] }))
            }
            Shape::Node(Kind::Item(item), _) => fn_item_value(cx, expr).is_some_and(|named| self.canonical(named) == *item).then_some(bound),
            Shape::Node(expected, _) => {
                let (kind, parts) = self.node(cx, effect(cx, expr))?;
                if kind == *expected { self.parts(cx, form, ctxt, shape, &parts, bound) } else { None }
            }
        }
    }
}

impl Form {
    fn terminator(&self, cx: &LateContext<'_>, kind: Kind, expr: &Expr<'_>) -> Option<&'static str> {
        let looped = matches!(kind, Kind::While | Kind::Loop | Kind::For);
        let discarded = !looped && self.unit && !cx.typeck_results().expr_ty(expr).is_unit();
        match cx.tcx.parent_hir_node(expr.hir_id) {
            Node::Stmt(Stmt { kind: StmtKind::Semi(_), .. }) => Some(""),
            Node::Stmt(_) | Node::Block(_) if looped => Some(";"),
            _ => (!looped && !discarded).then_some(""),
        }
    }

    fn sound<'tcx>(&self, cx: &LateContext<'tcx>, ctxt: SyntaxContext, bound: &[Option<&'tcx Expr<'tcx>>; HOLES]) -> bool {
        self.repeated.is_empty()
            || bound.iter().enumerate().filter_map(|(hole, held)| Some((hole, held.as_ref()?.peel_borrows()))).all(|(hole, held)| {
                repeatable(cx, held)
                    && !cx.typeck_results().expr_ty(held).peel_refs().has_significant_drop(cx.tcx, cx.typing_env())
                    && self.repeated.iter().filter(|&&repeated| repeated != hole).filter_map(|&repeated| bound[repeated]).all(|repeated| {
                        for_each_expr_without_closures(held, |part| if eq_expr_value(cx, ctxt, repeated.peel_borrows(), part) { ControlFlow::Break(()) } else { ControlFlow::Continue(()) }).is_none()
                    })
            })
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

    fn written(&mut self, expr: &Expr<'_>) -> Sugg<'static> { Sugg::hir_with_context(self.cx, expr, self.ctxt, "..", &mut self.applicability) }

    fn borrowed(&mut self, mutability: Mutability, held: &Expr<'_>, operand: bool) -> Sugg<'static> {
        let typeck = self.cx.typeck_results();
        let target = typeck.expr_ty_adjusted(held);
        let borrow = |written: Sugg<'static>| if mutability.is_mut() { written.mut_addr() } else { written.addr() };
        if !operand {
            let place = held.peel_borrows();
            let written = self.written(place);
            if typeck.expr_ty(place).is_ref() { written } else { borrow(written) }
        } else if typeck.expr_ty(held) == target {
            self.written(held)
        } else {
            typeck.expr_adjustments(held).iter().take_while_inclusive(|step| step.target != target).fold(self.written(held), |written, step| match step.kind {
                Adjust::Deref(_) => written.deref(),
                Adjust::Borrow(_) => borrow(written),
                _ => written,
            })
        }
    }

    fn callee(&self, callee: &ast::Expr) -> Option<String> {
        let parent = |item| impl_owner(self.cx.tcx, item).opt_def_id().unwrap_or_else(|| self.cx.tcx.parent(item));
        let (item, text) = (self.form.called?, pprust::expr_to_string(callee));
        let qualifier = for_each_expr_without_closures(self.expr, |part| match part.kind {
            ExprKind::Call(Expr { kind: ExprKind::Path(path), span, .. }, _)
                if span.ctxt() == self.ctxt
                    && let Some(last) = path_name(path).filter(|last| last.lo() > span.lo())
                    && fn_def_id(self.cx, part).is_some_and(|written| parent(written) == parent(item)) =>
                ControlFlow::Break(span.with_hi(last.lo())),
            _ => ControlFlow::Continue(()),
        });
        match qualifier {
            Some(qualifier) => Some(format!("{}{}", snippet(self.cx, qualifier, ".."), self.cx.tcx.item_name(item))),
            None => match text.strip_prefix("::") {
                Some(_) => (std_or_core(self.cx) == Some("std")).then_some(text),
                None => text.starts_with('<').then_some(text),
            },
        }
    }

    fn render(&mut self, form: &ast::Expr, operand: bool) -> Option<Sugg<'static>> {
        match &form.kind {
            ast::ExprKind::Path(None, named) if let [segment] = &*named.segments => self.hole(segment.ident.as_str()),
            ast::ExprKind::AddrOf(_, mutability, part) if let Some(hole) = self.form.rewrite.holes.iter().position(|&(hole, _)| pprust::expr_to_string(part) == hole) =>
                Some(self.borrowed(*mutability, self.holes[hole], operand)),
            ast::ExprKind::Binary(operator, left, right) => Some(make_binop(operator.node, &self.render(left, true)?, &self.render(right, true)?)),
            ast::ExprKind::MethodCall(call) => {
                let (receiver, arguments) = (self.render(&call.receiver, true)?.maybe_paren(), call.args.iter().map(|argument| self.render(argument, false)).collect::<Option<Vec<_>>>()?);
                Some(Sugg::NonParen(format!("{receiver}.{}({})", call.seg.ident, arguments.iter().format(", ")).into()))
            }
            ast::ExprKind::Try(part) => Some(Sugg::NonParen(format!("{}?", self.render(part, true)?.maybe_paren()).into())),
            ast::ExprKind::Call(callee, arguments) => {
                let arguments = arguments.iter().map(|argument| self.render(argument, false)).collect::<Option<Vec<_>>>()?;
                Some(Sugg::NonParen(format!("{}({})", self.callee(callee)?, arguments.iter().format(", ")).into()))
            }
            _ => None,
        }
    }
}

struct Compiler<'compiler, 'tcx> {
    tcx: TyCtxt<'tcx>,
    holes: &'static [(&'static str, &'static [&'static str])],
    types: Vec<Option<SimplifiedType>>,
    copies: &'compiler mut FxHashMap<DefId, DefId>,
}

impl Compiler<'_, '_> {
    fn form(&mut self, shared: &Shared, rewrite: &'static Rewrite, variant: usize, before: &str) -> Option<Form> {
        self.types = rewrite
            .holes
            .iter()
            .map(|(_, types)| match types.get(variant).or_else(|| types.first()) {
                Some(held) => self.held(held).map(Some),
                None => Some(None),
            })
            .collect::<Option<_>>()?;
        let after = self.parsed(rewrite.after)?;
        let before = self.parsed(before)?;
        let (Shape::Node(head, parts), _) = self.shape(&after)? else { return None };
        let called = Shape::Node(head, parts).called();
        let (shape, _) = self.shape(&before)?;
        let gate = called.map_or(Gate::Open, |called| Gate::item(self.tcx, shared.msrv, Some(called)));
        gate.open().then(|| Form {
            rewrite,
            types: self.types.clone(),
            repeated: shape.holes().into_iter().duplicates().collect(),
            unit: matches!(head, Kind::Call(item) if self.tcx.fn_sig(item).skip_binder().skip_binder().output().is_unit()),
            shape,
            after,
            called,
            gate,
        })
    }

    fn parsed(&self, form: &str) -> Option<Box<ast::Expr>> {
        let form = form.to_owned();
        new_parser_from_source_str(&self.tcx.sess.psess, FileName::anon_source_code(&form), form, StripTokens::Nothing)
            .map_err(|refused| refused.into_iter().for_each(|diagnostic| diagnostic.emit()))
            .ok()?
            .parse_expr()
            .map_err(|refused| refused.emit())
            .ok()
    }

    fn held(&self, named: &str) -> Option<SimplifiedType> {
        match PrimTy::from_name(Symbol::intern(named)) {
            Some(PrimTy::Int(width)) => Some(SimplifiedType::Int(width)),
            Some(PrimTy::Uint(width)) => Some(SimplifiedType::Uint(width)),
            Some(PrimTy::Float(width)) => Some(SimplifiedType::Float(width)),
            Some(PrimTy::Str) => Some(SimplifiedType::Str),
            Some(PrimTy::Bool) => Some(SimplifiedType::Bool),
            Some(PrimTy::Char) => Some(SimplifiedType::Char),
            None => path(self.tcx, PathNS::Type, named).map(SimplifiedType::Adt),
        }
    }

    fn named(&mut self, written: &ast::Expr) -> Option<DefId> {
        let found = lookup_path_str(self.tcx, PathNS::Value, &pprust::expr_to_string(written).trim_start_matches("::").replace(['<', '>'], ""));
        let (&first, copies) = found.split_first()?;
        self.copies.extend(copies.iter().map(|&copy| (copy, first)));
        Some(first)
    }

    fn member(&self, receiver: Option<SimplifiedType>, name: Symbol) -> Option<DefId> {
        let inherent = receiver.into_iter().flat_map(|held| iter::chain(self.tcx.incoherent_impls(held), held.def().into_iter().flat_map(|owner| self.tcx.inherent_impls(owner)))).copied();
        let traits = [sym::Iterator, sym::ToString, sym::ToOwned, sym::Into].into_iter().filter_map(|implemented| self.tcx.get_diagnostic_item(implemented));
        inherent.chain(traits).find_map(|owner| self.tcx.associated_items(owner).filter_by_name_unhygienic(name).next()).map(|member| member.def_id)
    }

    fn output(&self, called: DefId) -> Option<SimplifiedType> { simplify_type(self.tcx, self.tcx.fn_sig(called).skip_binder().skip_binder().output().peel_refs(), TreatParams::AsRigid) }

    fn nodes<'form>(&mut self, kind: Kind, parts: impl IntoIterator<Item = &'form ast::Expr>) -> Option<Shape> {
        Some(Shape::Node(kind, parts.into_iter().map(|part| Some(self.shape(part)?.0)).collect::<Option<_>>()?))
    }

    fn shape(&mut self, form: &ast::Expr) -> Option<(Shape, Option<SimplifiedType>)> {
        fn run(block: &ast::Block) -> impl Iterator<Item = &ast::Expr> {
            block.stmts.iter().filter_map(|statement| match &statement.kind {
                ast::StmtKind::Expr(part) | ast::StmtKind::Semi(part) => Some(&**part),
                _ => None,
            })
        }

        let untyped = |shape| (shape, None);
        match &form.kind {
            ast::ExprKind::Paren(inner) => self.shape(inner),
            ast::ExprKind::Path(..) => match self.holes.iter().position(|&(hole, _)| pprust::expr_to_string(form) == hole) {
                Some(hole) => Some((Shape::Hole(hole), self.types[hole])),
                None => self.named(form).map(|item| untyped(Shape::Node(Kind::Item(item), Vec::new()))),
            },
            ast::ExprKind::Call(callee, arguments) => {
                let item = self.named(callee)?;
                Some((self.nodes(Kind::Call(item), arguments.iter().map(|argument| &**argument))?, self.output(item)))
            }
            ast::ExprKind::MethodCall(call) => {
                let (_, receiver) = self.shape(&call.receiver)?;
                let called = self.member(receiver, call.seg.ident.name)?;
                Some((self.nodes(Kind::Call(called), iter::once(&call.receiver).chain(&call.args).map(|part| &**part))?, self.output(called)))
            }
            ast::ExprKind::Lit(literal) => match LitKind::from_token_lit(*literal).ok()? {
                LitKind::Bool(value) => Some(Kind::Flag(value)),
                LitKind::Int(value, _) => Some(Kind::Integer(value.get())),
                _ => None,
            }
            .map(|kind| untyped(Shape::Node(kind, Vec::new()))),
            ast::ExprKind::AddrOf(_, mutability, part) => self.nodes(Kind::Borrow(*mutability), [&**part]).map(untyped),
            ast::ExprKind::Unary(operator, part) => self.nodes(Kind::Unary(mem::discriminant(operator)), [&**part]).map(untyped),
            ast::ExprKind::Binary(operator, left, right) => {
                let (kind, operands) = ordered(operator.node, &**left, &**right);
                self.nodes(kind, operands).map(untyped)
            }
            ast::ExprKind::Assign(place, value, _) => self.nodes(Kind::Assign, [&**place, &**value]).map(untyped),
            ast::ExprKind::AssignOp(operator, place, value) => self.nodes(Kind::Update(mem::discriminant(&operator.node)), [&**place, &**value]).map(untyped),
            ast::ExprKind::Range(start, Some(end), RangeLimits::HalfOpen) => self.nodes(Kind::Range { started: start.is_some() }, start.iter().chain([end]).map(|bound| &**bound)).map(untyped),
            ast::ExprKind::Try(part) => self.nodes(Kind::Try, [&**part]).map(untyped),
            ast::ExprKind::While(condition, body, _) => self.nodes(Kind::While, iter::once(&**condition).chain(run(body))).map(untyped),
            ast::ExprKind::ForLoop(looped) => self.nodes(Kind::For, iter::once(&*looped.iter).chain(run(&looped.body))).map(untyped),
            ast::ExprKind::If(condition, then, None) => self.nodes(Kind::If, iter::once(&**condition).chain(run(then))).map(untyped),
            ast::ExprKind::Loop(body, ..) => self.nodes(Kind::Loop, run(body)).map(untyped),
            ast::ExprKind::Break(None, None) => Some(untyped(Shape::Node(Kind::Break, Vec::new()))),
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

fn written(span: Span) -> Span { if span.desugaring_kind().is_some() { span.ctxt().outer_expn_data().call_site } else { span } }

fn path_name(path: &QPath<'_>) -> Option<Span> {
    match path {
        QPath::Resolved(_, path) => path.segments.last().map(|segment| segment.ident.span),
        QPath::TypeRelative(_, segment) => Some(segment.ident.span),
    }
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

fn effect<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) -> &'tcx Expr<'tcx> {
    peel_hir_expr_while(expr, |expr| match expr.kind {
        ExprKind::DropTemps(inner) => Some(inner),
        ExprKind::Block(block, _) => statements(block)?.into_iter().exactly_one().ok(),
        ExprKind::Call(_, [dropped]) if fn_def_id(cx, expr).is_diag_item(cx, sym::mem_drop) => Some(dropped),
        _ => None,
    })
}

fn operand(cx: &LateContext<'_>, expr: &Expr<'_>) -> bool {
    get_parent_expr(cx, expr).is_some_and(|parent| match parent.kind {
        ExprKind::MethodCall(_, receiver, ..) | ExprKind::Field(receiver, _) | ExprKind::Index(receiver, ..) => receiver.hir_id == expr.hir_id,
        ExprKind::Unary(..) | ExprKind::AddrOf(..) | ExprKind::Cast(..) | ExprKind::Binary(..) => true,
        _ => false,
    })
}
