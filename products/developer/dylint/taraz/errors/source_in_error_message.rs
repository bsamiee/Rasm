use core::iter;

use clippy_utils::sym;
use rustc_ast::LitKind;
use rustc_ast::token::{self, TokenKind};
use rustc_ast::tokenstream::TokenTree;
use rustc_attr_ir::{Attribute, HasAttrs as _};
use rustc_hir::{HirId, Item, ItemKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{FieldDef, VariantDef};
use rustc_parse_format::{ParseMode, Parser, Piece, Position};
use rustc_span::{Span, Symbol};

use crate::definitions::helper_arguments;
use crate::errors::classification::derives;
use crate::origins::expanded_externally;
use crate::report::emit;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(SOURCE_IN_ERROR_MESSAGE: "`#[error(\"..\")]` messages that print the variant's `#[source]`, `#[from]`, or `source` field");

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx Item<'tcx>) {
        fn printed_source(cx: &LateContext<'_>, variant: &VariantDef) -> Option<(HirId, Span, String, String)> {
            let tcx = cx.tcx;
            let [error, source] = ["error", "source"].map(Symbol::intern);
            let node = tcx.local_def_id_to_hir_id(variant.def_id.as_local()?);
            let (span, written) = helper_arguments(tcx, variant.def_id, error).next()?;
            let tokens = written.iter().map(|tree| if let TokenTree::Token(token, _) = tree { Some(&token.kind) } else { None }).collect::<Vec<_>>();
            let mut groups = tokens.split(|kind| matches!(kind, Some(TokenKind::Comma)));
            let text = match groups.next()? {
                [Some(TokenKind::Literal(literal))] if let Ok(LitKind::Str(text, _)) = LitKind::from_token_lit(*literal) => Some(text),
                _ => None,
            }?;
            let arguments = groups
                .filter(|group| !group.is_empty())
                .map(|group| {
                    let (name, value) = match group {
                        [Some(TokenKind::Ident(name, _)), Some(TokenKind::Eq), value @ ..] => (Some(*name), value),
                        value => (None, value),
                    };
                    let field = match value {
                        [Some(TokenKind::Dot), Some(TokenKind::Ident(field, _) | TokenKind::Literal(token::Lit { kind: token::LitKind::Integer, symbol: field, .. }))] => Some(*field),
                        _ => None,
                    };
                    (name, field)
                })
                .collect::<Vec<_>>();

            let marked = |field: &FieldDef| {
                field.did.get_attrs(&tcx).iter().any(|marker| matches!(marker, Attribute::DeriveHelper(helper) if [source, sym::from].iter().any(|&name| *helper.path.segments == [name])))
            };
            let named = |name: Symbol| variant.fields.iter().find(|field| field.name == name).filter(|field| field.name == source || marked(field)).map(|_| name.to_string());

            let mut pieces = Parser::new(text.as_str(), None, None, false, ParseMode::Format).peekable();
            let first = pieces.next()?;
            let source_only = matches!(first, Piece::NextArgument(_)) && pieces.peek().is_none();
            let shown =
                iter::once(first).chain(pieces).filter_map(|piece| if let Piece::NextArgument(argument) = piece { Some(argument.position) } else { None }).find_map(|position| match position {
                    Position::ArgumentNamed(name) => {
                        let name = Symbol::intern(name);
                        arguments.iter().find(|&&(label, _)| label == Some(name)).map_or_else(|| named(name), |&(_, field)| field.and_then(named))
                    }
                    Position::ArgumentIs(index) if arguments.is_empty() => named(sym::integer(index)),
                    Position::ArgumentIs(index) | Position::ArgumentImplicitlyIs(index) =>
                        arguments.iter().filter(|(label, _)| label.is_none()).nth(index).and_then(|&(_, field)| field).and_then(named),
                })?;
            let help = if source_only { format!("state the failure in the message in place of field `{shown}`") } else { format!("delete field `{shown}` from the message") };
            Some((node, span, format!("`{}` message prints its source field `{shown}`", variant.name), help))
        }

        if let ItemKind::Struct(..) | ItemKind::Enum(..) = item.kind
            && !expanded_externally(cx, item.span)
            && derives(cx, cx.tcx.type_of(item.owner_id).instantiate_identity().skip_normalization(), sym::Error)
        {
            cx.tcx
                .adt_def(item.owner_id)
                .variants()
                .iter()
                .filter_map(|variant| printed_source(cx, variant))
                .for_each(|(node, span, message, help)| emit(cx, SOURCE_IN_ERROR_MESSAGE, node, span, message, |diag| _ = diag.help(help)));
        }
    }
}
