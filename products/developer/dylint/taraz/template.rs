use core::iter;
use core::mem::{self, Discriminant};
use core::ops::ControlFlow;
use std::rc::Rc;

use clippy_utils::higher::{ForLoop, Range, RangeTy, While};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{eq_expr_value, fn_def_id, peel_hir_expr_while, sym};
use itertools::Itertools as _;
use rustc_ast::{AssignOpKind, BinOpKind, BorrowKind, LitKind, Mutability, UnOp};
use rustc_data_structures::fx::FxHashMap;
use rustc_data_structures::smallvec::SmallVec;
use rustc_hir::def_id::DefId;
use rustc_hir::{Block, Expr, ExprKind, LetStmt, LoopSource, MatchSource, Node, Pat, PatKind, Stmt, StmtKind};
use rustc_lint::{LateContext, Lint};
use rustc_middle::ty::TyCtxt;
use rustc_middle::ty::fast_reject::{SimplifiedType, TreatParams, simplify_type};

use crate::bodies::{fn_item_value, repeatable};
use crate::gate::Gate;
use crate::origins::expanded_externally;
use crate::passes::Shared;

// --- [MODULES] -------------------------------------------------------------------------

mod compile;
mod render;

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
    types: Rc<[Option<SimplifiedType>]>,
    repeated: Vec<usize>,
    unit: bool,
    parts: Vec<Shape>,

    after: Rc<rustc_ast::Expr>,
    called: Option<DefId>,
    gate: Gate,
}

impl Form {
    fn independent<'tcx>(&self, cx: &LateContext<'tcx>, holes: &[&'tcx Expr<'tcx>]) -> bool {
        let typeck = cx.typeck_results();
        let held = holes.iter().enumerate().map(|(hole, &held)| (hole, held.peel_borrows()));
        held.clone().all(|(_, held)| repeatable(cx, held) && !typeck.expr_ty(held).peel_refs().has_significant_drop(cx.tcx, cx.typing_env()))
            && held.cartesian_product(self.repeated.iter().copied()).filter(|&((hole, _), repeated)| repeated != hole).all(|((_, held), repeated)| {
                let repeated = holes[repeated];
                for_each_expr_without_closures(held, |part| match part {
                    _ if eq_expr_value(cx, repeated.span.ctxt(), repeated.peel_borrows(), part) => ControlFlow::Break(()),
                    _ => ControlFlow::Continue(()),
                })
                .is_none()
            })
    }
}

#[derive(Default)]
pub(crate) struct Templates {
    forms: FxHashMap<Kind, Vec<Form>>,
    copies: FxHashMap<DefId, DefId>,
}

impl Templates {
    pub(crate) fn compile(tcx: TyCtxt<'_>, shared: &Shared<'_>, rewrites: &'static [Rewrite]) -> Self {
        let mut templates = Self::default();
        rewrites.iter().filter(|rewrite| shared.active(rewrite.lint)).for_each(|rewrite| compile::prepare(tcx, shared.msrv, rewrite, &mut templates));
        templates
    }

    pub(crate) fn check<'tcx>(&self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let span = if expr.span.desugaring_kind().is_some() { expr.span.ctxt().outer_expn_data().call_site } else { expr.span };
        let looped = matches!(expr.kind, ExprKind::Loop(..) | ExprKind::DropTemps(_));
        let terminator = |unit: bool| match cx.tcx.parent_hir_node(expr.hir_id) {
            Node::Stmt(Stmt { kind: StmtKind::Semi(_), .. }) => Some(""),
            Node::Stmt(_) | Node::Block(_) if looped => Some(";"),
            _ => (!looped && (!unit || typeck.expr_ty(expr).is_unit())).then_some(""),
        };

        let found = self.node(cx, expr).filter(|_| !expanded_externally(cx, span)).and_then(|(kind, parts)| {
            self.forms.get(&kind)?.iter().find_map(|form| {
                let suffix = terminator(form.unit)?;
                let mut slots = iter::repeat_n(None, form.types.len()).collect::<SmallVec<[_; 3]>>();
                bind(self, cx, &form.types, &form.parts, &parts, &mut slots)?;
                let holes = slots.into_iter().collect::<Option<SmallVec<[_; 3]>>>()?;
                ((form.repeated.is_empty() || form.independent(cx, &holes)) && form.rewrite.when.is_none_or(|when| when(cx, expr, &holes))).then_some((form, suffix, holes))
            })
        });

        found.into_iter().for_each(|(form, suffix, holes)| render::report(cx, expr, span, form, suffix, &holes));
    }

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

    fn canonical(&self, item: DefId) -> DefId { self.copies.get(&item).copied().unwrap_or(item) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bind<'tcx>(templates: &Templates, cx: &LateContext<'tcx>, types: &[Option<SimplifiedType>], shapes: &[Shape], parts: &[&'tcx Expr<'tcx>], bound: &mut [Option<&'tcx Expr<'tcx>>]) -> Option<()> {
    (shapes.len() == parts.len()).then_some(())?;
    let peel = |expr: &'tcx Expr<'tcx>| match expr.kind {
        ExprKind::DropTemps(inner) => Some(inner),
        ExprKind::Block(block, _) => statements(block)?.into_iter().exactly_one().ok(),
        ExprKind::Call(_, [dropped]) if fn_def_id(cx, expr).is_diag_item(cx, sym::mem_drop) => Some(dropped),
        _ => None,
    };
    iter::zip(shapes, parts).try_for_each(|(shape, &part)| match shape {
        &Shape::Hole(hole) => {
            let fits = types[hole].is_none_or(|held| simplify_type(cx.tcx, cx.typeck_results().expr_ty_adjusted(part).peel_refs(), TreatParams::AsRigid) == Some(held));
            let repeats = bound[hole].is_none_or(|earlier| eq_expr_value(cx, earlier.span.ctxt(), earlier.peel_borrows(), part.peel_borrows()));
            (fits && repeats).then(|| _ = bound[hole].get_or_insert(part))
        }
        Shape::Node(expected, children) => {
            let (_, inner) = templates.node(cx, peel_hir_expr_while(part, peel)).filter(|(kind, _)| kind == expected)?;
            bind(templates, cx, types, children, &inner, bound)
        }
    })
}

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
