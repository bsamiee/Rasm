use core::cell::LazyCell;
use core::{iter, mem};
use std::rc::Rc;

use clippy_utils::paths::{PathNS, lookup_path};
use clippy_utils::sym;
use itertools::Itertools as _;
use rustc_ast::{LitKind, RangeLimits};
use rustc_data_structures::fx::FxHashMap;
use rustc_data_structures::smallvec::SmallVec;
use rustc_errors::FatalError;
use rustc_hir::PrimTy;
use rustc_hir::def_id::DefId;
use rustc_middle::ty::TyCtxt;
use rustc_middle::ty::fast_reject::{SimplifiedType, TreatParams, simplify_type};
use rustc_parse::lexer::StripTokens;
use rustc_parse::{new_parser_from_source_str, unwrap_or_emit_fatal};
use rustc_span::{FileName, Symbol, kw};

use super::{Form, Kind, Rewrite, Shape, Templates, ordered};
use crate::definitions::path;
use crate::gate::Gate;

// --- [TYPES] ---------------------------------------------------------------------------

struct Compiler<'compiler, 'tcx> {
    tcx: TyCtxt<'tcx>,
    holes: &'static [(&'static str, &'static [&'static str])],
    types: &'compiler [Option<SimplifiedType>],

    called: Option<DefId>,
    copies: &'compiler mut FxHashMap<DefId, DefId>,
}

impl Compiler<'_, '_> {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn templates(tcx: TyCtxt<'_>, msrv: Option<rustc_attr_ir::RustcVersion>, rewrites: &'static [Rewrite]) -> Templates {
    let mut templates = Templates::default();
    rewrites.iter().for_each(|rewrite| prepare(tcx, msrv, rewrite, &mut templates));
    templates
}

fn prepare(tcx: TyCtxt<'_>, msrv: Option<rustc_attr_ir::RustcVersion>, rewrite: &'static Rewrite, templates: &mut Templates) {
    let parse = |source: &str| {
        unwrap_or_emit_fatal(new_parser_from_source_str(&tcx.sess.psess, FileName::anon_source_code(source), source.to_owned(), StripTokens::Nothing)).parse_expr().unwrap_or_else(|refused| {
            refused.emit();
            FatalError.raise()
        })
    };
    let variants = rewrite.holes.iter().map(|(_, types)| types.len()).max().unwrap_or_default().max(1);
    let replacements = LazyCell::new(|| Rc::<rustc_ast::Expr>::from(parse(rewrite.after)));
    let before = rewrite.before.iter().map(|&source| LazyCell::new(move || parse(source))).collect::<SmallVec<[_; 6]>>();

    (0..variants)
        .filter_map(|variant| {
            rewrite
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
                .collect::<Option<Rc<[_]>>>()
        })
        .for_each(|types| {
            let mut compiler = Compiler { tcx, holes: rewrite.holes, types: &types, called: None, copies: &mut templates.copies };
            let replacement = compiler.shape(&replacements).and_then(|(written, _)| {
                let called = compiler.called;
                let gate = called.map_or(Gate::Open, |called| Gate::item(tcx, msrv, Some(called)));
                let unit = matches!(written, Shape::Node(Kind::Call(item), _) if tcx.fn_sig(item).skip_binder().skip_binder().output().is_unit());
                gate.open().then_some((called, gate, unit))
            });

            before
                .iter()
                .filter_map(|before| {
                    let (called, gate, unit) = replacement?;
                    let (shape, _) = compiler.shape(before)?;
                    let head = match &shape {
                        Shape::Node(head, _) => Some(*head),
                        Shape::Hole(_) => None,
                    }?;
                    Some((head, Form { rewrite, types: types.clone(), repeated: holes(&shape).into_iter().duplicates().collect(), unit, shape, after: replacements.clone(), called, gate }))
                })
                .for_each(|(head, form)| templates.forms.entry(head).or_default().push(form));
        });
}

fn holes(shape: &Shape) -> Vec<usize> {
    match shape {
        &Shape::Hole(hole) => vec![hole],
        Shape::Node(_, parts) => parts.iter().flat_map(holes).collect(),
    }
}
