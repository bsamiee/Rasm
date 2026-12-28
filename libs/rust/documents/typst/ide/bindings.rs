use core::iter::successors;
use core::ops::Range;
use std::borrow::Cow;

use ecow::EcoString;
use itertools::Itertools as _;
use typst::foundations::{Binding, Module, ParamInfo, Value};
use typst_ide::{IdeWorld, NamedItem, analyze_expr, analyze_import, named_items};
use typst_syntax::ast::{self, AstNode as _};
use typst_syntax::{LinkedNode, Source, Span, Spanned, SyntaxKind, SyntaxMode, parse_code, parse_math};

use super::observed;
use crate::files::Storage;
use crate::{Change, Editor, Project, Sources, TypstError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct References {
    pub mut(self) world: Project<Sources>,
    pub mut(self) definition: Spanned<EcoString>,
    pub mut(self) utf16: Vec<Spanned<Range<usize>>>,
}

// --- [PROJECTION] ----------------------------------------------------------------------

impl Project<Sources> {
    #[must_use]
    pub fn references(&self, span: Span) -> Option<References> {
        let selected = self.node(span)?;
        let origin = resolve(self, &selected)?;
        let name = self.node(origin)?.get().cast::<ast::Ident<'_>>()?.get();
        let utf16 = self
            .identifiers(name)
            .filter(|(_, node)| node.span() == origin || node.span() == selected.span() || resolve(self, node) == Some(origin))
            .filter_map(|(source, node)| {
                let lines = source.lines();
                let range = node.range();
                Some(Spanned::new(lines.byte_to_utf16(range.start)?..lines.byte_to_utf16(range.end)?, node.span()))
            })
            .collect();
        Some(References { world: self.clone(), definition: Spanned::new(name.clone(), origin), utf16 })
    }

    fn node(&self, span: Span) -> Option<LinkedNode<'_>> { observed(self.files.dependency(span.id()?)?.source)?.find(span) }

    fn identifiers<'revision>(&'revision self, name: &'revision str) -> impl Iterator<Item = (&'revision Source, LinkedNode<'revision>)> {
        self.files.dependencies().filter_map(|(_, file)| observed(file.source)).flat_map(move |source| {
            successors(LinkedNode::new(source.root()).leftmost_leaf(), LinkedNode::next_leaf)
                .filter(move |node| matches!(node.kind(), SyntaxKind::Ident | SyntaxKind::MathIdent) && node.leaf_text() == name)
                .map(move |node| (source, node))
        })
    }
}

impl References {
    pub fn rename(&self, editor: &mut Project<Editor<impl Storage>>, name: &str) -> Result<(), TypstError> {
        let parsed = |syntax: typst_syntax::SyntaxNode, kind| matches!(syntax.children().as_slice(), [node] if node.kind() == kind && node.leaf_text() == name);
        let math = || self.utf16.iter().filter_map(|site| self.world.node(site.span)).any(|node| node.kind() == SyntaxKind::MathIdent);
        let invalid = (!parsed(parse_code(name), SyntaxKind::Ident)).then_some(SyntaxMode::Code).or_else(|| (!parsed(parse_math(name), SyntaxKind::MathIdent) && math()).then_some(SyntaxMode::Math));
        let changes = self.utf16.iter().rev().filter_map(|site| Some(Change::Replace { file: site.span.id()?, range: site.v.clone(), text: Cow::Borrowed(name) }));
        match invalid {
            Some(kind) => Err(TypstError::Identifier { name: name.to_owned(), kind }),
            None if name == self.definition.v => Ok(()),
            None => self.capture(name).map_or_else(|| editor.revise_observed(&self.world, changes), |span| Err(TypstError::Capture { name: name.to_owned(), span })),
        }
    }

    fn capture(&self, name: &str) -> Option<Span> {
        let current = &self.definition;
        let edited = self.utf16.iter().filter_map(|site| self.world.node(site.span));
        let existing = self.world.identifiers(name).map(|(_, node)| node);
        edited
            .chain(existing)
            .filter(|node| match node.parent_kind() {
                Some(SyntaxKind::ImportItemPath | SyntaxKind::RenamedImportItem) => false,
                Some(SyntaxKind::FieldAccess | SyntaxKind::MathFieldAccess) => node.index() == 0,
                Some(SyntaxKind::Named) => node.index() > 0,
                _ => true,
            })
            .find_map(|node| {
                let projected = lexical(&self.world, &node, name, None, Some(current));
                ((projected == Some(current.span)) != (node.leaf_text() == &current.v)).then(|| node.span())
            })
    }
}

// --- [RESOLUTION] ----------------------------------------------------------------------

fn resolve(world: &Project<Sources>, node: &LinkedNode<'_>) -> Option<Span> {
    let parent = node.parent()?;
    let name = node.leaf_text();
    let parameter = |value: &Value| match value {
        Value::Func(function) if let ParamInfo::Closure(param) = function.param(name)? => Some(world.node(param.span)?.cast::<ast::Named<'_>>()?.name().span()),
        _ => None,
    };
    match (node.kind(), parent.kind()) {
        (SyntaxKind::Ident, SyntaxKind::ImportItemPath) => imported(world, parent, parent.cast()?, node.cast()?),
        (SyntaxKind::Ident, SyntaxKind::RenamedImportItem) => Some(node.span()),
        (SyntaxKind::Ident, SyntaxKind::Named) if node.index() == 0 => match parent.parent_kind()? {
            SyntaxKind::Params => Some(node.span()),
            SyntaxKind::Args => {
                let call = parent.parent()?.parent()?;
                let callee = call.find(call.cast::<ast::FuncCall<'_>>()?.callee().span())?;
                analyze_expr(world, &callee).iter().map(|(value, _)| parameter(value)).all_equal_value().ok()?
            }
            _ => None,
        },
        (SyntaxKind::Ident | SyntaxKind::MathIdent, SyntaxKind::FieldAccess | SyntaxKind::MathFieldAccess) if node.index() > 0 => {
            let target = parent.children().next()?;
            match analyze_expr(world, &target).as_slice() {
                [] => lexical(world, &target, target.leaf_text(), Some(name), None),
                values => values.iter().map(|(value, _)| value.scope()?.get(name).map(Binding::span)).all_equal_value().ok()?,
            }
        }
        (SyntaxKind::Ident | SyntaxKind::MathIdent, _) => lexical(world, node, name, None, None),
        _ => None,
    }
}

fn imported(world: &dyn IdeWorld, node: &LinkedNode<'_>, path: ast::ImportItemPath<'_>, component: ast::Ident<'_>) -> Option<Span> {
    let source = successors(node.parent(), |parent| parent.parent()).find_map(|parent| parent.find(parent.cast::<ast::ModuleImport<'_>>()?.source().span()))?;
    let module = analyze_import(world, &source)?;
    let target = path.iter().take_while(|ident| ident.span() != component.span()).try_fold(&module, |value, ident| Some(value.scope()?.get(&ident)?.read()))?;
    target.scope()?.get(&component).map(Binding::span)
}

fn import_binding(world: &dyn IdeWorld, node: &LinkedNode<'_>, name: &str, origin: Span) -> Span {
    successors(Some(node.clone()), |node| node.parent().cloned())
        .flat_map(|ancestor| successors(Some(ancestor), LinkedNode::prev_sibling))
        .find_map(|node| {
            let import = node.cast::<ast::ModuleImport<'_>>()?;
            match import.imports()? {
                ast::Imports::Items(items) => match items.iter().find(|item| item.bound_name().get() == name)? {
                    ast::ImportItem::Renamed(alias) => Some(alias.new_name().span()),
                    ast::ImportItem::Simple(_) => Some(origin),
                },
                ast::Imports::Wildcard => analyze_import(world, &node.find(import.source().span())?)?.scope()?.get(name).map(Binding::span),
            }
        })
        .unwrap_or(origin)
}

fn lexical(world: &dyn IdeWorld, node: &LinkedNode<'_>, name: &str, field: Option<&str>, rename: Option<&Spanned<EcoString>>) -> Option<Span> {
    let accepts = |bound: &str, span| bound == name || rename.is_some_and(|current| span == current.span && bound == current.v);
    let parents = || successors(node.parent(), |parent| parent.parent());
    let params = || parents().filter(|parent| parent.kind() == SyntaxKind::Params);
    let declared = params().filter_map(|parent| parent.get().cast::<ast::Params<'_>>()).flat_map(ast::Params::children).any(|param| match param {
        ast::Param::Pos(pattern) => pattern.bindings().iter().any(|ident| ident.span() == node.span()),
        ast::Param::Spread(spread) => spread.sink_ident().is_some_and(|ident| ident.span() == node.span()),
        ast::Param::Named(_) => false,
    });
    let hidden = |span| parents().filter_map(|parent| parent.cast::<ast::LetBinding<'_>>()).any(|binding| binding.kind().bindings().iter().any(|bound| bound.span() == span));
    let default = |span| params().filter_map(|params| params.parent()?.cast::<ast::Closure<'_>>()?.name()).any(|bound| bound.span() == span);
    let lookup = |item: NamedItem<'_>| {
        let (span, scope) = match item {
            NamedItem::Var(ident) if accepts(&ident, ident.span()) && (ident.span() == node.span() || !hidden(ident.span())) => Some((ident.span(), None)),
            NamedItem::Fn(ident) if accepts(&ident, ident.span()) && !default(ident.span()) => Some((ident.span(), None)),
            NamedItem::Import(bound, span, Some(value)) if bound == name || rename.is_some_and(|current| bound == &current.v) => {
                let binding = import_binding(world, node, bound, span);
                accepts(bound, binding).then(|| (binding, value.scope()))
            }
            NamedItem::Import(bound, span, None) if accepts(bound, span) => Some((Span::detached(), None)),
            NamedItem::Module(bound, span, module) if accepts(bound, span) => Some((span, module.map(Module::scope))),
            _ => None,
        }?;
        Some(match field {
            Some(key) => scope.and_then(|scope| scope.get(key)).map(Binding::span),
            None => Some(span),
        })
    };
    declared.then(|| node.span()).or_else(|| named_items(world, node.clone(), lookup).flatten())
}
