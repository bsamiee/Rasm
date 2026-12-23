use core::cell::LazyCell;

use clippy_utils::macros::{FormatArgsStorage, find_assert_args, first_node_macro_backtrace, is_panic, macro_backtrace};
use clippy_utils::paths::PathNS;
use clippy_utils::res::{MaybeDef as _, MaybeQPath as _};
use clippy_utils::{eq_expr_value, fn_def_id, is_inside_always_const_context, peel_blocks, peel_blocks_with_stmt, sym};
use rustc_ast::{FormatArgsPiece, FormatPlaceholder, FormatTrait};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{Body, Expr, ExprKind, LetStmt, Node, StmtKind};
use rustc_lint::{LateContext, LateLintPass, Lint};
use rustc_span::{ExpnId, MacroKind, Span};

use crate::bodies::{literal_or_const, parameter, receiver_and_arguments};
use crate::definitions::{item_path, path, paths, resolve};
use crate::gate::Gate;
use crate::origins::expanded_externally;
use crate::places::pattern_variant;
use crate::report::emit;

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, shared| {
    const ON_NONE: (&str, &str) = ("`None`", "convert `None` into an error with `ok_or_else` and return it with `?`");
    const ON_ERR: (&str, &str) = ("`Err`", "return the error with `?`");
    const ON_OK: (&str, &str) = ("`Ok`", "match the `Result` and handle `Ok`");
} Pass {
    format_args: FormatArgsStorage = shared.format_args.clone(),
    methods: FxHashMap<DefId, (&'static Lint, (&'static str, &'static str))> = [(sym::option_unwrap, (UNWRAP_USED_IN_MACRO, ON_NONE)), (sym::option_expect, (EXPECT_USED_IN_MACRO, ON_NONE))]
        .into_iter()
        .filter_map(|(method, reported)| Some((tcx.get_diagnostic_item(method)?, reported)))
        .chain(resolve(
            tcx,
            PathNS::Value,
            &[
                ("core::result::Result::unwrap", (UNWRAP_USED_IN_MACRO, ON_ERR)),
                ("core::result::Result::unwrap_err", (UNWRAP_USED_IN_MACRO, ON_OK)),
                ("core::result::Result::expect", (EXPECT_USED_IN_MACRO, ON_ERR)),
                ("core::result::Result::expect_err", (EXPECT_USED_IN_MACRO, ON_OK)),
            ],
        ))
        .collect(),

    pins: FxHashSet<DefId> = match Gate::item(tcx, shared.msrv, path(tcx, PathNS::Macro, "core::pin::pin")) {
        Gate::Closed => FxHashSet::default(),
        Gate::Open | Gate::Feature(_) => paths(tcx, PathNS::Macro, &["tokio::pin"]),
    },
    pin_sites: FxHashMap<LocalDefId, FxHashSet<ExpnId>> = FxHashMap::default(),
};
    UNWRAP_USED_IN_MACRO: "runtime `unwrap` and `unwrap_err` on `Option` and `Result` inside local declarative macros",
    EXPECT_USED_IN_MACRO: "runtime `expect` and `expect_err` on `Option` and `Result` inside local declarative macros",
    PANIC_IN_MACRO: "`panic!`, `todo!`, `unimplemented!`, and `unreachable!` inside a local `macro_rules!` expansion",
    PRINT_IN_MACRO: "`print!`, `println!`, `eprint!`, and `eprintln!` inside a local `macro_rules!` expansion",
    USE_DEBUG_IN_MACRO: "`{:?}` in `print!`, `println!`, `eprint!`, `eprintln!`, `write!`, and `writeln!` inside a local `macro_rules!` expansion",
    TOKIO_PIN: "Tokio pinning macros with the standard `core::pin::pin!` replacement outside external macro output",
);

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_local(&mut self, cx: &LateContext<'tcx>, local: &'tcx LetStmt<'tcx>) {
        if !self.pins.is_empty()
            && let Some(call) = macro_backtrace(local.span).find(|call| self.pins.contains(&call.def_id) && !expanded_externally(cx, call.span))
            && self.pin_sites.entry(cx.tcx.hir_enclosing_body_owner(local.hir_id)).or_default().insert(call.expn)
        {
            emit(cx, TOKIO_PIN, local.hir_id, call.span, format!("`{}!` duplicates standard pinning", cx.tcx.def_path_str(call.def_id)), |diag| {
                diag.help("bind pinned values with `core::pin::pin!`");
            });
        }
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        fn validates(cx: &LateContext<'_>, constructor: DefId, predicate: DefId, seen: &mut FxHashSet<DefId>) -> Option<bool> {
            let owner = constructor.as_local().filter(|_| seen.insert(constructor))?;
            let body = cx.tcx.hir_maybe_body_owned_by(owner)?;
            let typeck = cx.tcx.typeck(owner);
            let result = peel_blocks(body.value);
            let succeeds = |value: &Expr<'_>| {
                matches!(peel_blocks(value).kind, ExprKind::Call(head, [_])
                if matches!(head.res(typeck).ctor_parent(cx).and_then(|variant| cx.tcx.lang_items().from_def_id(variant)), Some(LangItem::OptionSome | LangItem::ResultOk)))
            };
            let validation = match result.kind {
                ExprKind::MethodCall(method, test, ..) if typeck.expr_ty(test).is_bool() && matches!(method.ident.name, sym::then | sym::then_some | sym::ok_or | sym::ok_or_else) => test,
                ExprKind::If(test, accepted, _) if succeeds(accepted) => test.peel_drop_temps(),
                ExprKind::Block(block, _)
                    if block.expr.is_some_and(succeeds)
                        && let StmtKind::Expr(branch) | StmtKind::Semi(branch) = block.stmts.last()?.kind
                        && let ExprKind::If(condition, _, None) = branch.kind
                        && let ExprKind::Let(binding) = condition.peel_drop_temps().kind
                        && pattern_variant(cx.tcx, typeck, binding.pat).is_lang_item(cx, LangItem::ResultErr) =>
                    binding.init,
                _ => result,
            };
            let (called, argument) = match validation.kind {
                ExprKind::Call(head, [argument]) => Some((head.res(typeck).opt_def_id()?, argument)),
                _ => None,
            }?;
            match (called == predicate, parameter(body, argument.peel_borrows())) {
                (true, Some(0)) => Some(true),
                (false, Some(0)) => validates(cx, called, predicate, seen),
                (false, None) if matches!(result.kind, ExprKind::Block(..)) && result.span.from_expansion() => validates(cx, called, predicate, seen),
                _ => None,
            }
        }

        let asserted = || {
            if let Some((_, built, _)) = receiver_and_arguments(expr)
                && let ExprKind::Call(_, [argument]) = built.kind
                && literal_or_const(cx.typeck_results(), argument)
                && let Node::Block(block) = cx.tcx.parent_hir_node(expr.hir_id)
                && let StmtKind::Semi(first) | StmtKind::Expr(first) = block.stmts.first()?.kind
                && let ExprKind::ConstBlock(constant) = first.kind
                && first.span.ctxt() == expr.span.ctxt()
                && let assertion = peel_blocks_with_stmt(cx.tcx.hir_body(constant.body).value)
                && let Some(call) = macro_backtrace(assertion.span).next()
                && call.def_id.is_diag_item(cx, sym::assert_macro)
                && let Some((condition, _)) = find_assert_args(cx, assertion, call.expn)
                && let ExprKind::Call(_, [checked]) = condition.kind
                && eq_expr_value(cx, argument.span.ctxt(), checked, argument)
            {
                validates(cx, fn_def_id(cx, built)?, fn_def_id(cx, condition)?, &mut FxHashSet::default())
            } else {
                None
            }
        };

        let local = |span: Span| macro_backtrace(span).next().is_some_and(|call| call.kind == MacroKind::Bang && call.def_id.is_local());
        let compile_time = LazyCell::new(|| is_inside_always_const_context(cx.tcx, expr.hir_id));
        (expr.span.from_expansion() && !*compile_time && local(expr.span))
            .then(|| fn_def_id(cx, expr))
            .flatten()
            .and_then(|method| Some((method, *self.methods.get(&method)?)))
            .filter(|&(method, _)| cx.tcx.item_name(method) != sym::expect || asserted() != Some(true))
            .into_iter()
            .for_each(|(method, (lint, (failure, help)))| {
                let span = match expr.kind {
                    ExprKind::MethodCall(segment, ..) => segment.ident.span.to(expr.span.shrink_to_hi()),
                    _ => expr.span,
                };
                emit(cx, lint, expr.hir_id, span, format!("`{}` in a local macro expansion panics on {failure}", item_path(cx, method)), |diag| {
                    diag.help(help);
                });
            });

        first_node_macro_backtrace(cx, expr).filter(|call| local(call.span)).for_each(|call| {
            let name = cx.tcx.item_name(call.def_id);
            let kind = cx.tcx.get_diagnostic_name(call.def_id);

            let output = match kind {
                Some(sym::print_macro | sym::println_macro) => Some("stdout"),
                Some(sym::eprint_macro | sym::eprintln_macro) => Some("stderr"),
                _ => None,
            };
            output.into_iter().for_each(|stream| {
                emit(cx, PRINT_IN_MACRO, expr.hir_id, call.span, format!("`{name}!` in a local macro expansion writes to {stream}"), |diag| {
                    diag.help(format!("emit a `tracing` event in place of `{name}!`"));
                });
            });

            ((output.is_some() || matches!(kind, Some(sym::write_macro | sym::writeln_macro)))
                && self
                    .format_args
                    .get(cx, expr, call.expn)
                    .is_some_and(|args| args.template.iter().any(|piece| matches!(piece, FormatArgsPiece::Placeholder(FormatPlaceholder { format_trait: FormatTrait::Debug, .. })))))
            .then_some(())
            .into_iter()
            .for_each(|()| {
                emit(cx, USE_DEBUG_IN_MACRO, expr.hir_id, call.span, format!("`{name}!` in a local macro expansion formats through `Debug`"), |diag| {
                    diag.help("format through `Display` with `{}`");
                });
            });

            match kind {
                Some(sym::todo_macro | sym::unimplemented_macro) => Some(format!("replace `{name}!` with the implementation")),
                _ if !*compile_time && (is_panic(cx, call.def_id) || kind == Some(sym::unreachable_macro)) =>
                    Some(String::from("return a typed error for a failure the input causes, or state the invariant in the types")),
                _ => None,
            }
            .into_iter()
            .for_each(|help| {
                emit(cx, PANIC_IN_MACRO, expr.hir_id, call.span, format!("`{name}!` in a local macro expansion panics"), |diag| {
                    diag.help(help);
                });
            });
        });
    }

    fn check_body_post(&mut self, cx: &LateContext<'tcx>, body: &Body<'tcx>) { self.pin_sites.remove(&cx.tcx.hir_body_owner_def_id(body.id())); }
}
