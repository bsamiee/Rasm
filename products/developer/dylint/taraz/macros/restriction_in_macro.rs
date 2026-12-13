use clippy_utils::macros::{FormatArgsStorage, first_node_macro_backtrace, is_panic, macro_backtrace};
use clippy_utils::paths::PathNS;
use clippy_utils::{fn_def_id, is_inside_always_const_context, sym};
use rustc_ast::{FormatArgsPiece, FormatTrait};
use rustc_attr_ir::RustcVersion;
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::{DefId, LocalDefId};
use rustc_hir::{Body, Expr, ExprKind, LetStmt};
use rustc_lint::{LateContext, LateLintPass, Lint};
use rustc_middle::ty::TyCtxt;
use rustc_span::{ExpnId, MacroKind, Span};

use crate::{Gate, emit, expanded_externally, item_path, path, paths, resolve};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    format_args: FormatArgsStorage,
    methods: FxHashMap<DefId, (&'static Lint, (&'static str, &'static str))>,
    pins: FxHashSet<DefId>,
    pin_sites: FxHashMap<LocalDefId, FxHashSet<ExpnId>>,
}

lint! {
    Pass;
    UNWRAP_USED_IN_MACRO: "runtime `unwrap` and `unwrap_err` on `Option` and `Result` inside a local declarative macro",
    EXPECT_USED_IN_MACRO: "runtime `expect` and `expect_err` on `Option` and `Result` inside a local declarative macro",
    PANIC_IN_MACRO: "`panic!`, `todo!`, `unimplemented!`, and `unreachable!` inside a local `macro_rules!` expansion",
    PRINT_IN_MACRO: "`print!`, `println!`, `eprint!`, and `eprintln!` inside a local `macro_rules!` expansion",
    USE_DEBUG_IN_MACRO: "`{:?}` in `print!`, `println!`, `eprint!`, `eprintln!`, `write!`, and `writeln!` inside a local `macro_rules!` expansion",
    TOKIO_PIN: "Tokio pinning macros with the standard `core::pin::pin!` replacement outside external macro output",
}

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, format_args: FormatArgsStorage, msrv: Option<RustcVersion>) -> Self {
        const ON_NONE: (&str, &str) = ("`None`", "convert `None` into an error with `ok_or_else` and return it with `?`");
        const ON_ERR: (&str, &str) = ("`Err`", "return the error with `?`");
        const ON_OK: (&str, &str) = ("`Ok`", "match the `Result` and handle `Ok`");
        Self {
            format_args,
            methods: [(sym::option_unwrap, (UNWRAP_USED_IN_MACRO, ON_NONE)), (sym::option_expect, (EXPECT_USED_IN_MACRO, ON_NONE))]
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
            pins: match Gate::item(tcx, msrv, path(tcx, PathNS::Macro, "core::pin::pin")) {
                Gate::Closed => FxHashSet::default(),
                Gate::Open | Gate::Feature(_) => paths(tcx, PathNS::Macro, &["tokio::pin"]),
            },
            pin_sites: FxHashMap::default(),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        if expr.span.from_expansion() {
            let local = |span: Span| macro_backtrace(span).next().is_some_and(|call| call.kind == MacroKind::Bang && call.def_id.is_local());
            let compile_time = is_inside_always_const_context(cx.tcx, expr.hir_id);
            (!compile_time && local(expr.span))
                .then(|| {
                    let method = fn_def_id(cx, expr)?;
                    Some((method, *self.methods.get(&method)?))
                })
                .into_iter()
                .flatten()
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
                let debug = || {
                    self.format_args
                        .get(cx, expr, call.expn)
                        .is_some_and(|args| args.template.iter().any(|piece| matches!(piece, FormatArgsPiece::Placeholder(argument) if argument.format_trait == FormatTrait::Debug)))
                };
                ((output.is_some() || matches!(kind, Some(sym::write_macro | sym::writeln_macro))) && debug()).then_some(()).into_iter().for_each(|()| {
                    emit(cx, USE_DEBUG_IN_MACRO, expr.hir_id, call.span, format!("`{name}!` in a local macro expansion formats through `Debug`"), |diag| {
                        diag.help("format through `Display` with `{}`");
                    });
                });
                let help = match kind {
                    Some(sym::todo_macro | sym::unimplemented_macro) => Some(format!("replace `{name}!` with the implementation")),
                    _ if !compile_time && (is_panic(cx, call.def_id) || kind == Some(sym::unreachable_macro)) =>
                        Some(String::from("return a typed error for a failure the input causes, or state the invariant in the types")),
                    _ => None,
                };
                if let Some(help) = help {
                    emit(cx, PANIC_IN_MACRO, expr.hir_id, call.span, format!("`{name}!` in a local macro expansion panics"), |diag| _ = diag.help(help));
                }
            });
        }
    }

    fn check_body_post(&mut self, cx: &LateContext<'tcx>, body: &Body<'tcx>) { self.pin_sites.remove(&cx.tcx.hir_body_owner_def_id(body.id())); }
}
