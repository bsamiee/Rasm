use core::cell::{OnceCell, RefCell};
use core::hash::Hash;
use core::ops::ControlFlow;
use core::{iter, mem};
use std::rc::Rc;

use clippy_utils::consts::ConstEvalCtxt;
use clippy_utils::macros::macro_backtrace;
use clippy_utils::res::MaybeQPath as _;
use clippy_utils::source::{SpanExt as _, walk_span_to_context};
use clippy_utils::{SpanlessEq, over, sym, tokenize_with_text};
use itertools::{Either, Itertools as _};
use rustc_ast::Label;
use rustc_data_structures::fingerprint::Fingerprint;
use rustc_data_structures::fx::{FxBuildHasher, FxHashMap, FxIndexMap};
use rustc_data_structures::stable_hash::{StableHash as _, StableHasher};
use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::intravisit::{self, Visitor as _};
use rustc_hir::{AnonConst, BinOpKind, Block, Expr, ExprKind, HirId, HirIdMap, ItemId, Pat, QPath, StmtKind};
use rustc_infer::infer::TyCtxtInferExt as _;
use rustc_lexer::TokenKind::{BlockComment, CloseBrace, LineComment, OpenBrace, Semi, Whitespace};
use rustc_lint::LateContext;
use rustc_middle::hir::nested_filter;
use rustc_middle::ty::{
    self, Binder, BottomUpFolder, Clauses, FnSig, GenericArgKind, GenericArgs, PolyFnSig, Ty, TyCtxt, TypeFoldable, TypeFolder, TypeSuperFoldable as _, TypeVisitableExt as _, TypeckResults,
    TypingEnv, Unnormalized,
};
use rustc_span::{Pos as _, Span, SyntaxContext, kw};
use rustc_trait_selection::traits::{ObligationCause, ObligationCtxt};

use crate::bodies::{constructed, parameters_match, pattern_matches};
use crate::definitions::impl_owner;
use crate::types::awaited_output;

// --- [TYPES] ---------------------------------------------------------------------------

enum Resolved<'tcx> {
    Item(DefId),
    Type(Ty<'tcx>),
    Const(ty::Const<'tcx>),
    ConstParameter(u32),
    Body(usize),
    Ordered(BinOpKind, [&'tcx Expr<'tcx>; 2]),
}

enum Syntax<'tcx> {
    Open(&'tcx Expr<'tcx>),
    Close,
    Block(&'tcx Block<'tcx>),
    Pattern(&'tcx Pat<'tcx>),
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) struct Callable<'tcx> {
    pub(crate) declaration: (PolyFnSig<'tcx>, Clauses<'tcx>),
    pub(crate) attributes: Fingerprint,
}

#[derive(Default)]
pub(crate) struct Bodies<'tcx> {
    operations: RefCell<FxHashMap<LocalDefId, Option<Rc<[Resolved<'tcx>]>>>>,
    syntax: RefCell<FxHashMap<LocalDefId, Option<Rc<[Syntax<'tcx>]>>>>,
    callables: RefCell<FxHashMap<LocalDefId, Option<Callable<'tcx>>>>,
    implementations: OnceCell<FxHashMap<LocalDefId, Vec<(DefId, LocalDefId)>>>,
}

impl<'tcx> Bodies<'tcx> {
    pub(crate) fn implementations(&self, tcx: TyCtxt<'tcx>) -> &FxHashMap<LocalDefId, Vec<(DefId, LocalDefId)>> {
        self.implementations.get_or_init(|| {
            tcx.all_local_trait_impls(())
                .iter()
                .flat_map(|(&implemented, implementations)| implementations.iter().map(move |&implementation| (implemented, implementation)))
                .filter_map(|implementation @ (_, local)| Some((tcx.type_of(local).instantiate_identity().skip_normalization().peel_refs().ty_adt_def()?.did().as_local()?, implementation)))
                .into_grouping_map_with_hasher(FxBuildHasher)
                .collect()
        })
    }

    pub(crate) fn callable(&self, tcx: TyCtxt<'tcx>, function: LocalDefId) -> Option<Callable<'tcx>> {
        *self.callables.borrow_mut().entry(function).or_insert_with(|| {
            let signature = tcx.fn_sig(function).instantiate_identity().skip_normalization().map_bound(|signature| match tcx.asyncness(function) {
                ty::Asyncness::Yes if let Some(output) = tcx.get_impl_future_output_ty(signature.output()) =>
                    FnSig { inputs_and_output: tcx.mk_type_list_from_iter(signature.inputs().iter().copied().chain([output])), ..signature },
                ty::Asyncness::Yes | ty::Asyncness::No => signature,
            });
            let clauses = tcx.mk_clauses_from_iter(tcx.clauses_of(function).instantiate_identity(tcx).clauses.into_iter().map(Unnormalized::skip_normalization));
            let declaration = declaration(tcx, normalized(tcx, function.to_def_id(), Unnormalized::new((signature, clauses)))?, owner(tcx, function));
            let attributes = tcx.codegen_fn_attrs(function);
            let exported = (attributes.contains_extern_indicator() || attributes.foreign_item_symbol_alias.is_some()).then_some(function.to_def_id());
            let qualifiers = (
                tcx.constness(function),
                tcx.asyncness(function),
                tcx.visibility(function),
                tcx.opt_associated_item(function.to_def_id()).is_some_and(|associated| associated.defaultness(tcx).is_default()),
            );
            let attributes = tcx.with_stable_hashing_context(|mut context| {
                let mut hasher = StableHasher::new();
                context.while_hashing_spans(false, |context| (qualifiers, attributes, exported).stable_hash(context, &mut hasher));
                hasher.finish()
            });
            Some(Callable { declaration, attributes })
        })
    }

    pub(crate) fn equal<F, E>(&self, cx: &LateContext<'tcx>, left_function: LocalDefId, right_function: LocalDefId, differ: F, equivalent: E) -> Option<Vec<(HirId, HirId)>>
    where
        F: FnMut(&TypeckResults<'tcx>, &Expr<'_>, &TypeckResults<'tcx>, &Expr<'_>) -> bool,
        E: Fn(Ty<'tcx>, Ty<'tcx>) -> bool,
    {
        let [left_owner, right_owner] = [left_function, right_function].map(|item| impl_owner(cx.tcx, item.to_def_id()));
        let same_type = |left_type, right_type| equivalent(canonical(cx.tcx, left_type, left_owner), canonical(cx.tcx, right_type, right_owner));
        let [left_operations, right_operations] = [self.operations(cx.tcx, left_function)?, self.operations(cx.tcx, right_function)?];
        over(&left_operations, &right_operations, |left_operation, right_operation| match (left_operation, right_operation) {
            (Resolved::Item(left_item), Resolved::Item(right_item)) => left_item == right_item,
            (Resolved::Type(left_type), Resolved::Type(right_type)) => equivalent(*left_type, *right_type),
            (Resolved::Const(left_const), Resolved::Const(right_const)) => left_const == right_const,
            (Resolved::ConstParameter(left_index), Resolved::ConstParameter(right_index)) => left_index == right_index,
            (Resolved::Body(left_start), Resolved::Body(right_start)) => left_start == right_start,
            (Resolved::Ordered(left_op, _), Resolved::Ordered(right_op, _)) => left_op == right_op,
            (
                Resolved::Item(_) | Resolved::Type(_) | Resolved::Const(_) | Resolved::ConstParameter(_) | Resolved::Body(_) | Resolved::Ordered(..),
                Resolved::Item(_) | Resolved::Type(_) | Resolved::Const(_) | Resolved::ConstParameter(_) | Resolved::Body(_) | Resolved::Ordered(..),
            ) => false,
        })
        .then_some(())?;

        let syntax = |function| self.syntax.borrow_mut().entry(function).or_insert_with(|| desugared_syntax(cx.tcx, function)).clone();
        match [left_function, right_function].map(syntax) {
            [None, None] => spanless_differences(cx, [left_function, right_function], [&left_operations, &right_operations], differ, same_type),
            [Some(left_syntax), Some(right_syntax)] => desugared_differences(cx, [left_function, right_function], [&left_syntax, &right_syntax], differ, same_type),
            [Some(_), None] | [None, Some(_)] => None,
        }
    }

    fn operations(&self, tcx: TyCtxt<'tcx>, owner: LocalDefId) -> Option<Rc<[Resolved<'tcx>]>> {
        struct BodyScope<'tcx> {
            tcx: TyCtxt<'tcx>,
            typeck: &'tcx TypeckResults<'tcx>,
            operations: Vec<Resolved<'tcx>>,
        }

        impl<'tcx> intravisit::Visitor<'tcx> for BodyScope<'tcx> {
            type Result = ControlFlow<()>;

            fn visit_expr(&mut self, ex: &'tcx Expr<'tcx>) -> Self::Result {
                let Self { tcx, typeck, .. } = *self;
                let ordered = match ex.kind {
                    ExprKind::Binary(operator, left, right) if swapped(operator.node).is_some() && commuted(typeck, ex).is_none() => Some(Resolved::Ordered(operator.node, [left, right])),
                    _ => None,
                };
                let path = ex.res(typeck);
                let called = match path {
                    Res::Def(DefKind::Fn | DefKind::AssocFn | DefKind::AssocConst, called) => Some(called),
                    _ => typeck.type_dependent_def_id(ex.hir_id),
                };
                let nested = match (ex.kind, typeck.expr_ty(ex).kind()) {
                    (ExprKind::Closure(closure), ty::Closure(_, args)) => Some((args.as_closure().sig_as_fn_ptr_ty(), closure.body)),
                    (ExprKind::Closure(closure), ty::CoroutineClosure(_, args)) => Some((args.as_coroutine_closure().signature_parts_ty(), closure.body)),
                    (ExprKind::Closure(closure), ty::Coroutine(_, args)) => {
                        let signature = args.as_coroutine().sig();
                        Some((Ty::new_tup(tcx, &[signature.resume_ty, signature.yield_ty, signature.return_ty]), closure.body))
                    }
                    (ExprKind::ConstBlock(constant), _) => Some((tcx.type_of(constant.def_id).instantiate_identity().skip_normalization(), constant.body)),
                    _ => None,
                };
                let item = called.and_then(|called| resolved_item(tcx, called, typeck.node_args(ex.hir_id)));
                self.operations.extend(
                    [ordered, item.map(|(declared, _)| Resolved::Item(declared))]
                        .into_iter()
                        .flatten()
                        .chain(item.into_iter().flat_map(|(_, arguments)| arguments.iter()).filter_map(|argument| match argument.kind() {
                            GenericArgKind::Type(held) => Some(Resolved::Type(held)),
                            GenericArgKind::Const(held) => Some(Resolved::Const(held)),
                            GenericArgKind::Lifetime(_) => None,
                        }))
                        .chain(
                            [
                                const_parameter(tcx, typeck, path).map(Resolved::ConstParameter),
                                constructed(typeck, ex).map(|_| Resolved::Type(typeck.expr_ty(ex))),
                                nested.map(|(signature, _)| Resolved::Type(signature)),
                            ]
                            .into_iter()
                            .flatten(),
                        ),
                );
                let start = self.operations.len();
                nested.map_or(ControlFlow::Continue(()), |(_, body)| self.visit_body(tcx.hir_body(body)))?;
                self.operations.extend(nested.map(|_| Resolved::Body(start)));
                intravisit::walk_expr(self, ex)
            }

            fn visit_anon_const(&mut self, _: &'tcx AnonConst) -> Self::Result { ControlFlow::Break(()) }

            fn visit_nested_item(&mut self, _: ItemId) -> Self::Result { ControlFlow::Break(()) }
        }

        self.operations
            .borrow_mut()
            .entry(owner)
            .or_insert_with(|| {
                let output = match tcx.def_kind(owner) {
                    DefKind::Fn | DefKind::AssocFn => awaited_output(tcx, owner.to_def_id()),
                    _ => tcx.type_of(owner).instantiate_identity().skip_normalization(),
                };
                let mut scope = BodyScope { tcx, typeck: tcx.typeck(owner), operations: vec![Resolved::Type(output)] };
                scope.visit_body(tcx.hir_body_owned_by(owner)).continue_value()?;
                let owner_type = impl_owner(tcx, owner.to_def_id());
                Some(
                    scope
                        .operations
                        .into_iter()
                        .map(|operation| match operation {
                            Resolved::Type(held) => Resolved::Type(canonical(tcx, held, owner_type)),
                            Resolved::Const(held) => Resolved::Const(canonical(tcx, held, owner_type)),
                            kept @ (Resolved::Item(_) | Resolved::ConstParameter(_) | Resolved::Body(_) | Resolved::Ordered(..)) => kept,
                        })
                        .collect(),
                )
            })
            .clone()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPARISON]

fn spanless_differences<'tcx, F, S>(
    cx: &LateContext<'tcx>,
    [left_function, right_function]: [LocalDefId; 2],
    [left_operations, right_operations]: [&[Resolved<'tcx>]; 2],
    mut differ: F,
    same_type: S,
) -> Option<Vec<(HirId, HirId)>>
where
    F: FnMut(&TypeckResults<'tcx>, &Expr<'_>, &TypeckResults<'tcx>, &Expr<'_>) -> bool,
    S: Fn(Ty<'tcx>, Ty<'tcx>) -> bool,
{
    let [left_body, right_body] = [left_function, right_function].map(|function| cx.tcx.hir_body_owned_by(function));
    let bodies = RefCell::new(vec![(left_body.id(), right_body.id())]);
    let differences = RefCell::new(Vec::new());
    let mut spanless = SpanlessEq::new(cx).expr_fallback(|left_typeck, left_expr, right_typeck, right_expr| match (left_expr.kind, right_expr.kind) {
        (ExprKind::Closure(left_closure), ExprKind::Closure(right_closure))
            if left_closure.capture_clause == right_closure.capture_clause && left_closure.constness == right_closure.constness && left_closure.kind == right_closure.kind =>
        {
            bodies.borrow_mut().push((left_closure.body, right_closure.body));
            true
        }
        (ExprKind::Path(_), ExprKind::Path(_))
            if let Some(left) = identity(cx.tcx, left_typeck, left_expr)
                && Some(left) == identity(cx.tcx, right_typeck, right_expr)
                && same_type(left_typeck.expr_ty(left_expr), right_typeck.expr_ty(right_expr)) =>
            true,
        _ if differ(left_typeck, left_expr, right_typeck, right_expr) => {
            differences.borrow_mut().push((left_expr.hir_id, right_expr.hir_id));
            true
        }
        _ => false,
    });
    let mut inter = spanless.inter_expr(SyntaxContext::root());
    let trivia = |gap: &str| {
        tokenize_with_text(gap).all(|(kind, ..)| matches!(kind, Whitespace | OpenBrace | CloseBrace | Semi | LineComment { doc_style: None } | BlockComment { doc_style: None, terminated: true }))
    };
    let call_statements = |block: &Block<'_>| {
        let span = block.span;
        let atom = |expr: &Expr<'_>| matches!(expr.kind, ExprKind::Path(_) | ExprKind::Lit(_));
        (block.expr.is_none()
            && !block.stmts.is_empty()
            && !span.from_expansion()
            && block.stmts.iter().all(|statement| {
                span.contains(statement.span)
                    && statement.span.ctxt() == span.ctxt()
                    && match statement.kind {
                        StmtKind::Semi(Expr { kind: ExprKind::Call(callee, args) | ExprKind::MethodCall(_, callee, args, _), .. }) => atom(callee) && args.iter().all(atom),
                        _ => false,
                    }
            }))
        .then_some(())?;
        let range = span.get_source_range(cx)?;
        let source = range.as_str()?;
        iter::once(span.shrink_to_lo())
            .chain(block.stmts.iter().map(|statement| statement.span))
            .chain([span.shrink_to_hi()])
            .tuple_windows()
            .all(|(left, right)| source.get((left.hi() - span.lo()).to_usize()..(right.lo() - span.lo()).to_usize()).is_some_and(trivia))
            .then_some(())
    };
    let ordered = |operation: &Resolved<'tcx>| match *operation {
        Resolved::Ordered(_, operands) => Some(operands),
        Resolved::Item(_) | Resolved::Type(_) | Resolved::Const(_) | Resolved::ConstParameter(_) | Resolved::Body(_) => None,
    };

    (iter::from_fn(|| bodies.borrow_mut().pop()).all(|(left, right)| {
        parameters_match(cx.tcx, &mut inter.locals, left, right)
            && match (cx.tcx.hir_body(left).value.kind, cx.tcx.hir_body(right).value.kind) {
                (ExprKind::Block(left, None), ExprKind::Block(right, None)) if left.rules == right.rules && call_statements(left).is_some() && call_statements(right).is_some() =>
                    over(left.stmts, right.stmts, |left, right| inter.eq_stmt(left, right)),
                _ => inter.eq_body(left, right),
            }
    }) && iter::zip(left_operations.iter().filter_map(ordered), right_operations.iter().filter_map(ordered))
        .all(|(left, right)| iter::zip(left, right).all(|(left, right)| inter.eq_expr(left, right))))
    .then(|| differences.take())
}

fn desugared_syntax(tcx: TyCtxt<'_>, function: LocalDefId) -> Option<Rc<[Syntax<'_>]>> {
    struct Outline<'tcx> {
        tcx: TyCtxt<'tcx>,
        typeck: &'tcx TypeckResults<'tcx>,
        syntax: Vec<Syntax<'tcx>>,
    }

    impl<'tcx> intravisit::Visitor<'tcx> for Outline<'tcx> {
        type NestedFilter = nested_filter::OnlyBodies;

        fn maybe_tcx(&mut self) -> Self::MaybeTyCtxt { self.tcx }

        fn visit_block(&mut self, b: &'tcx Block<'tcx>) {
            self.syntax.push(Syntax::Block(b));
            intravisit::walk_block(self, b);
        }

        fn visit_pat(&mut self, p: &'tcx Pat<'tcx>) {
            self.syntax.push(Syntax::Pattern(p));
            intravisit::walk_pat(self, p);
        }

        fn visit_expr(&mut self, ex: &'tcx Expr<'tcx>) {
            self.syntax.push(Syntax::Open(ex));
            match ex.kind {
                ExprKind::Unary(_, Expr { kind: ExprKind::Lit(_), .. }) => {}
                ExprKind::Binary(..) if commuted(self.typeck, ex).is_some() => {}
                _ => intravisit::walk_expr(self, ex),
            }
            self.syntax.push(Syntax::Close);
        }
    }

    let mut outline = Outline { tcx, typeck: tcx.typeck(function), syntax: Vec::new() };
    outline.visit_body(tcx.hir_body_owned_by(function));
    let Outline { syntax, .. } = outline;
    syntax.iter().any(|node| matches!(node, Syntax::Open(expr) if expr.span.desugaring_kind().is_some())).then(|| syntax.into())
}

fn desugared_differences<'tcx, F, S>(cx: &LateContext<'tcx>, functions: [LocalDefId; 2], [left_syntax, right_syntax]: [&[Syntax<'tcx>]; 2], mut differ: F, same_type: S) -> Option<Vec<(HirId, HirId)>>
where
    F: FnMut(&TypeckResults<'tcx>, &Expr<'_>, &TypeckResults<'tcx>, &Expr<'_>) -> bool,
    S: Fn(Ty<'tcx>, Ty<'tcx>) -> bool,
{
    let [left_typeck, right_typeck] = functions.map(|function| cx.tcx.typeck(function));
    let [left_eval, right_eval] = [left_typeck, right_typeck].map(|typeck| ConstEvalCtxt::with_env(cx.tcx, TypingEnv::non_body_analysis(cx.tcx, typeck.hir_owner.def_id), typeck));
    let same_types = |left: &Expr<'_>, right: &Expr<'_>| same_type(left_typeck.expr_ty(left), right_typeck.expr_ty(right));
    let same_constant = |left: &Expr<'_>, right: &Expr<'_>| left_eval.eval(left).zip(right_eval.eval(right)).is_some_and(|(left_value, right_value)| left_value == right_value);
    let variant = |typeck: &TypeckResults<'tcx>, expr: &Expr<'_>, path: &QPath<'_>| {
        typeck.expr_ty(expr).ty_adt_def().map(|adt| adt.variant_index_with_id(adt.variant_of_res(typeck.qpath_res(path, expr.hir_id)).def_id))
    };
    let label = |held: Option<Label>| held.map(|label| label.ident.name);
    let same_expansion = |left: &Expr<'_>, right: &Expr<'_>| match (macro_backtrace(left.span).last(), macro_backtrace(right.span).last()) {
        (None, None) => true,
        (Some(left_call), Some(right_call)) =>
            left_call.def_id == right_call.def_id
                && !matches!(cx.tcx.get_diagnostic_name(left_call.def_id), Some(sym::todo_macro | sym::unimplemented_macro))
                && written(cx, left_call.span).is_some_and(|text| Some(text) == written(cx, right_call.span)),
        (Some(_), None) | (None, Some(_)) => false,
    };
    let same_path = |locals: &HirIdMap<HirId>, left: &Expr<'_>, right: &Expr<'_>| match (left.res(left_typeck), right.res(right_typeck)) {
        (Res::Local(left_local), Res::Local(right_local)) => locals.get(&left_local) == Some(&right_local),
        (Res::SelfCtor(_), Res::SelfCtor(_)) => true,
        _ => identity(cx.tcx, left_typeck, left).is_some_and(|item| Some(item) == identity(cx.tcx, right_typeck, right)) && same_types(left, right),
    };
    let same_kind = |locals: &HirIdMap<HirId>, left: &Expr<'_>, right: &Expr<'_>| match (&left.kind, &right.kind) {
        (ExprKind::Path(_), ExprKind::Path(_)) => same_path(locals, left, right),
        (ExprKind::Lit(_), ExprKind::Lit(_)) | (ExprKind::Unary(_, Expr { kind: ExprKind::Lit(_), .. }), ExprKind::Unary(_, Expr { kind: ExprKind::Lit(_), .. })) =>
            same_types(left, right) && same_constant(left, right),
        (ExprKind::Unary(left_op, _), ExprKind::Unary(right_op, _)) => left_op == right_op,
        (ExprKind::Binary(left_op, ..), ExprKind::Binary(right_op, ..)) => left_op.node == right_op.node,
        (ExprKind::AssignOp(left_op, ..), ExprKind::AssignOp(right_op, ..)) => left_op.node == right_op.node,
        (ExprKind::AddrOf(left_kind, left_mutability, _), ExprKind::AddrOf(right_kind, right_mutability, _)) => left_kind == right_kind && left_mutability == right_mutability,
        (ExprKind::Field(_, left_field), ExprKind::Field(_, right_field)) => left_field.name == right_field.name,
        (ExprKind::Break(left_target, _), ExprKind::Break(right_target, _)) | (ExprKind::Continue(left_target), ExprKind::Continue(right_target)) =>
            label(left_target.label) == label(right_target.label),
        (ExprKind::Loop(_, left_label, left_source, _), ExprKind::Loop(_, right_label, right_source, _)) => label(*left_label) == label(*right_label) && left_source == right_source,
        (ExprKind::Match(_, _, left_source), ExprKind::Match(_, _, right_source)) => mem::discriminant(left_source) == mem::discriminant(right_source),
        (ExprKind::Yield(_, left_source), ExprKind::Yield(_, right_source)) => mem::discriminant(left_source) == mem::discriminant(right_source),
        (ExprKind::Closure(left_closure), ExprKind::Closure(right_closure)) =>
            left_closure.capture_clause == right_closure.capture_clause && left_closure.constness == right_closure.constness && left_closure.kind == right_closure.kind,
        (ExprKind::Struct(left_path, left_fields, left_tail), ExprKind::Struct(right_path, right_fields, right_tail)) =>
            variant(left_typeck, left, left_path) == variant(right_typeck, right, right_path)
                && over(left_fields, right_fields, |left_field, right_field| left_field.ident.name == right_field.ident.name)
                && mem::discriminant(left_tail) == mem::discriminant(right_tail),
        (ExprKind::Cast(..), ExprKind::Cast(..)) | (ExprKind::Type(..), ExprKind::Type(..)) | (ExprKind::Repeat(..), ExprKind::Repeat(..)) => same_types(left, right),
        (ExprKind::Block(_, left_label), ExprKind::Block(_, right_label)) => label(*left_label) == label(*right_label),
        (ExprKind::Array(_), ExprKind::Array(_))
        | (ExprKind::Assign(..), ExprKind::Assign(..))
        | (ExprKind::Call(..), ExprKind::Call(..))
        | (ExprKind::ConstBlock(_), ExprKind::ConstBlock(_))
        | (ExprKind::DropTemps(_), ExprKind::DropTemps(_))
        | (ExprKind::If(..), ExprKind::If(..))
        | (ExprKind::Index(..), ExprKind::Index(..))
        | (ExprKind::Let(_), ExprKind::Let(_))
        | (ExprKind::MethodCall(..), ExprKind::MethodCall(..))
        | (ExprKind::Ret(_), ExprKind::Ret(_))
        | (ExprKind::Tup(_), ExprKind::Tup(_))
        | (ExprKind::Use(..), ExprKind::Use(..)) => true,
        _ => false,
    };
    let same = |locals: &HirIdMap<HirId>, left: &Expr<'_>, right: &Expr<'_>| same_expansion(left, right) && same_kind(locals, left, right);

    let mut differences = Vec::new();
    let mut agree = |locals: &HirIdMap<HirId>, left: &Expr<'_>, right: &Expr<'_>| {
        same_expansion(left, right)
            && (same_kind(locals, left, right)
                || differ(left_typeck, left, right_typeck, right) && {
                    differences.push((left.hir_id, right.hir_id));
                    true
                })
    };
    let mut locals = HirIdMap::default();
    over(left_syntax, right_syntax, |left_node, right_node| match (left_node, right_node) {
        (Syntax::Open(left), Syntax::Open(right)) => match (commuted(left_typeck, left), commuted(right_typeck, right)) {
            (Some((left_swapped, [left_first, left_last])), Some((_, [right_first, right_last]))) =>
                same_expansion(left, right)
                    && (matches!(right.kind, ExprKind::Binary(right_op, ..) if right_op.node == left_swapped) && same(&locals, left_last, right_first) && same(&locals, left_first, right_last)
                        || same_kind(&locals, left, right) && agree(&locals, left_first, right_first) && agree(&locals, left_last, right_last)),
            _ => agree(&locals, left, right),
        },
        (Syntax::Close, Syntax::Close) => true,
        (Syntax::Block(left), Syntax::Block(right)) =>
            left.rules == right.rules
                && left.expr.is_some() == right.expr.is_some()
                && over(left.stmts, right.stmts, |left_statement, right_statement| mem::discriminant(&left_statement.kind) == mem::discriminant(&right_statement.kind))
                && (left.span.from_expansion() && right.span.from_expansion() || unlowered(cx, left).is_some_and(|tokens| Some(tokens) == unlowered(cx, right))),
        (&Syntax::Pattern(left), &Syntax::Pattern(right)) => same_type(left_typeck.pat_ty(left), right_typeck.pat_ty(right)) && pattern_matches(&mut locals, [&left_eval, &right_eval], left, right),
        (Syntax::Open(_) | Syntax::Close | Syntax::Block(_) | Syntax::Pattern(_), Syntax::Open(_) | Syntax::Close | Syntax::Block(_) | Syntax::Pattern(_)) => false,
    })
    .then_some(differences)
}

fn unlowered(cx: &LateContext<'_>, block: &Block<'_>) -> Option<Vec<String>> {
    let span = block.span;
    (!span.from_expansion()).then_some(())?;
    iter::once(Some(span.shrink_to_lo()))
        .chain(block.stmts.iter().map(|statement| statement.span).chain(block.expr.map(|tail| tail.span)).map(|node| walk_span_to_context(node, span.ctxt())))
        .chain([Some(span.shrink_to_hi())])
        .tuple_windows()
        .map(|(left, right)| written(cx, left?.between(right?)))
        .collect()
}

fn written(cx: &LateContext<'_>, span: Span) -> Option<String> {
    let range = span.get_source_range(cx)?;
    let source = range.as_str()?;
    Some(tokenize_with_text(source).filter(|(kind, ..)| !matches!(kind, Whitespace)).map(|(_, token, _)| token).join(" "))
}

// --- [GROUPING]

pub(crate) fn ordered_groups<K, V>(rows: impl Iterator<Item = (K, V)>) -> impl Iterator<Item = (K, Vec<V>)>
where K: Eq + Hash {
    let mut groups = FxIndexMap::<_, Vec<_>>::default();
    rows.for_each(|(key, value)| groups.entry(key).or_default().push(value));
    groups.into_iter()
}

// --- [RESOLUTION]

pub(crate) fn owner(tcx: TyCtxt<'_>, function: LocalDefId) -> Option<Ty<'_>> {
    let item = function.to_def_id();
    impl_owner(tcx, item).or_else(|| tcx.trait_of_assoc(item).map(|_| tcx.types.self_param))
}

pub(crate) fn resolved_item<'tcx>(tcx: TyCtxt<'tcx>, called: DefId, arguments: GenericArgs<'tcx>) -> Option<(DefId, GenericArgs<'tcx>)> {
    match tcx.opt_associated_item(called).map(|item| item.container) {
        Some(ty::AssocContainer::TraitImpl(declared)) => {
            let owner = tcx.parent(called);
            let implemented = tcx.impl_trait_header(owner).trait_ref.instantiate(tcx, arguments).skip_normalization();
            Some((declared.ok()?, arguments.rebase_onto(tcx, owner, implemented.args)))
        }
        Some(ty::AssocContainer::Trait | ty::AssocContainer::InherentImpl) | None => Some((called, arguments)),
    }
}

fn identity(tcx: TyCtxt<'_>, typeck: &TypeckResults<'_>, expr: &Expr<'_>) -> Option<Either<DefId, u32>> {
    let path = expr.res(typeck);
    const_parameter(tcx, typeck, path).map(Either::Right).or_else(|| path.opt_def_id().map(Either::Left))
}

fn const_parameter(tcx: TyCtxt<'_>, typeck: &TypeckResults<'_>, path: Res) -> Option<u32> {
    match path {
        Res::Def(DefKind::ConstParam, parameter) => tcx.generics_of(typeck.hir_owner.def_id).param_def_id_to_index(tcx, parameter),
        _ => None,
    }
}

// --- [OPERAND_ORDER]

const fn swapped(operator: BinOpKind) -> Option<BinOpKind> {
    match operator {
        BinOpKind::Sub | BinOpKind::Rem | BinOpKind::Div | BinOpKind::Shl | BinOpKind::Shr => None,
        BinOpKind::Lt => Some(BinOpKind::Gt),
        BinOpKind::Le => Some(BinOpKind::Ge),
        BinOpKind::Ge => Some(BinOpKind::Le),
        BinOpKind::Gt => Some(BinOpKind::Lt),
        BinOpKind::Add | BinOpKind::Mul | BinOpKind::And | BinOpKind::Or | BinOpKind::BitXor | BinOpKind::BitAnd | BinOpKind::BitOr | BinOpKind::Eq | BinOpKind::Ne => Some(operator),
    }
}

fn commuted<'hir>(typeck: &TypeckResults<'_>, expr: &Expr<'hir>) -> Option<(BinOpKind, [&'hir Expr<'hir>; 2])> {
    let atomic = |operand: &Expr<'_>| matches!(operand.kind, ExprKind::Path(_) | ExprKind::Lit(_)) && typeck.expr_ty_adjusted(operand).is_primitive();
    match expr.kind {
        ExprKind::Binary(operator, left, right) if atomic(left) && atomic(right) => Some((swapped(operator.node)?, [left, right])),
        _ => None,
    }
}

// --- [TYPE_TRANSFORMS]

pub(crate) fn canonical<'tcx, T>(tcx: TyCtxt<'tcx>, value: T, owner: Option<Ty<'tcx>>) -> T
where T: TypeFoldable<TyCtxt<'tcx>> {
    declaration(tcx, tcx.erase_and_anonymize_regions(value), owner.map(|owner| tcx.erase_and_anonymize_regions(owner)))
}

pub(crate) fn declaration<'tcx, T>(tcx: TyCtxt<'tcx>, value: T, owner: Option<Ty<'tcx>>) -> T
where T: TypeFoldable<TyCtxt<'tcx>> {
    struct Declaration<'tcx> {
        tcx: TyCtxt<'tcx>,
        owner: Option<Ty<'tcx>>,
    }
    impl<'tcx> TypeFolder<TyCtxt<'tcx>> for Declaration<'tcx> {
        fn cx(&self) -> TyCtxt<'tcx> { self.tcx }

        fn fold_ty(&mut self, t: Ty<'tcx>) -> Ty<'tcx> {
            let ty = match t.kind() {
                ty::Param(parameter) => Ty::new_param(self.tcx, parameter.index, kw::Underscore),
                _ => t.super_fold_with(self),
            };
            match self.owner {
                Some(owner) if owner == ty => self.tcx.types.self_param,
                _ => ty,
            }
        }

        fn fold_region(&mut self, r: ty::Region<'tcx>) -> ty::Region<'tcx> {
            match r.kind() {
                ty::ReEarlyParam(parameter) => ty::Region::new_early_param(self.tcx, ty::EarlyParamRegion { index: parameter.index, name: kw::UnderscoreLifetime }),
                _ => r,
            }
        }

        fn fold_const(&mut self, c: ty::Const<'tcx>) -> ty::Const<'tcx> {
            match c.kind() {
                ty::ConstKind::Param(parameter) => ty::Const::new_param(self.tcx, ty::ParamConst { index: parameter.index, name: kw::Underscore }),
                _ => c.super_fold_with(self),
            }
        }

        fn fold_binder<U>(&mut self, t: Binder<'tcx, U>) -> Binder<'tcx, U>
        where U: TypeFoldable<TyCtxt<'tcx>> {
            self.tcx.anonymize_bound_vars(t).super_fold_with(self)
        }
    }
    let owner = owner.map(|owner| declaration(tcx, owner, None));
    value.fold_with(&mut Declaration { tcx, owner })
}

pub(crate) fn normalized<'tcx, T>(tcx: TyCtxt<'tcx>, owner: DefId, value: Unnormalized<'tcx, T>) -> Option<T>
where T: TypeFoldable<TyCtxt<'tcx>> + Copy {
    Some(value.skip_normalization()).filter(|stated| !stated.has_aliases()).or_else(|| {
        let (infcx, param_env) = tcx.infer_ctxt().build_with_typing_env(TypingEnv::non_body_analysis(tcx, owner));
        infcx.probe(|snapshot| {
            let obligations = ObligationCtxt::new(&infcx);
            let value = obligations.normalize(&ObligationCause::dummy(), param_env, value);
            let errors = obligations.evaluate_obligations_error_on_ambiguity();
            let value = infcx.deeply_resolve_ignoring_regions(value);
            (errors.no_errors() && !infcx.region_constraints_added_in_snapshot(snapshot) && !value.has_infer()).then_some(value)
        })
    })
}

pub(crate) fn substitute_types<'tcx, T, F>(tcx: TyCtxt<'tcx>, value: T, substitute: F) -> T
where
    T: TypeFoldable<TyCtxt<'tcx>>,
    F: Fn(Ty<'tcx>) -> Option<Ty<'tcx>>,
{
    value.fold_with(&mut BottomUpFolder { tcx, ty_op: |ty| substitute(ty).unwrap_or(ty), lt_op: |region| region, ct_op: |constant| constant })
}
