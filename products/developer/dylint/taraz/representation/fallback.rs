use core::iter;

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::paths::PathNS;
use clippy_utils::res::MaybeDef as _;
use clippy_utils::{DefinedTy, fn_def_id, get_expr_use_site, get_parent_expr, is_default_equivalent, is_default_equivalent_call, peel_blocks, sym};
use rustc_data_structures::fx::{FxHashMap, FxHashSet};
use rustc_hir::def_id::DefId;
use rustc_hir::{BinOpKind, Expr, ExprKind, Mutability, PatKind, UnOp};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::print::with_forced_trimmed_paths;
use rustc_middle::ty::{self, Ty, TyCtxt};
use rustc_span::STDLIB_STABLE_CRATES;

use crate::{Shared, emit, expanded_externally, impl_owner, is_text, paths, pointee, resolve};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Fallback {
    Value,
    Producer,
    Default,
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    methods: FxHashMap<DefId, Fallback>,
    paths: FxHashSet<DefId>,
}

lint! {
    Pass;
    EMPTY_STRING_DEFAULT: "`Option` and `Result` fallbacks producing an empty string, path, or OS string outside an argument or field of an external non-standard crate",
    SENTINEL_DEFAULT: "`Option` fallbacks producing a native number, flag, character, or borrowed slice default tested immediately",
}

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self {
            methods: resolve(
                tcx,
                PathNS::Value,
                &[
                    ("core::option::Option::unwrap_or", Fallback::Value),
                    ("core::option::Option::map_or", Fallback::Value),
                    ("core::option::Option::unwrap_or_else", Fallback::Producer),
                    ("core::option::Option::map_or_else", Fallback::Producer),
                    ("core::option::Option::unwrap_or_default", Fallback::Default),
                    ("core::option::Option::map_or_default", Fallback::Default),
                    ("core::result::Result::unwrap_or", Fallback::Value),
                    ("core::result::Result::map_or", Fallback::Value),
                    ("core::result::Result::unwrap_or_else", Fallback::Producer),
                    ("core::result::Result::map_or_else", Fallback::Producer),
                    ("core::result::Result::unwrap_or_default", Fallback::Default),
                    ("core::result::Result::map_or_default", Fallback::Default),
                ],
            ),
            paths: paths(tcx, PathNS::Type, &["std::ffi::OsStr", "std::ffi::OsString", "std::path::Path", "std::path::PathBuf", "camino::Utf8Path", "camino::Utf8PathBuf"]),
        }
    }

    fn textual<'tcx>(&self, cx: &LateContext<'tcx>, held: Ty<'tcx>) -> bool {
        match held.peel_refs().kind() {
            ty::Tuple(items) => items.iter().any(|item| self.textual(cx, item)),
            _ => is_text(cx, held) || pointee(cx, held).ty_adt_def().is_some_and(|adt| self.paths.contains(&adt.did())),
        }
    }

    fn empty<'tcx>(&self, cx: &LateContext<'tcx>, value: &'tcx Expr<'tcx>) -> bool {
        let value = peel_blocks(value);
        match value.kind {
            ExprKind::Tup(items) => items.iter().any(|item| self.textual(cx, cx.typeck_results().expr_ty(item)) && self.empty(cx, item)),
            _ => is_default_equivalent(cx, value),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let tested = |held: Ty<'tcx>| {
            let (used, outer) = iter::successors(get_parent_expr(cx, expr).map(|parent| (expr, parent)), |&(_, child)| get_parent_expr(cx, child).map(|parent| (child, parent)))
                .find(|(_, outer)| !matches!(outer.kind, ExprKind::DropTemps(_)))?;
            let empty = match outer.kind {
                ExprKind::Binary(operator, left, right) if matches!(operator.node, BinOpKind::Eq | BinOpKind::Ne) => {
                    let other = if left.hir_id == used.hir_id { right } else { left };
                    cx.typeck_results().expr_ty_adjusted(other) == held && is_default_equivalent(cx, other)
                }
                ExprKind::Binary(operator, ..) if matches!(operator.node, BinOpKind::And | BinOpKind::Or) => held.is_bool(),
                ExprKind::If(..) | ExprKind::Unary(UnOp::Not, _) => held.is_bool(),
                ExprKind::MethodCall(segment, receiver, [], _) if receiver.hir_id == used.hir_id && segment.ident.name == sym::is_empty =>
                    fn_def_id(cx, outer).and_then(|callee| impl_owner(cx.tcx, callee)).is_some_and(Ty::is_slice),
                ExprKind::Match(scrutinee, arms, _) if scrutinee.hir_id == used.hir_id => {
                    let constants = ConstEvalCtxt::new(cx);
                    arms.iter().any(|arm| match arm.pat.kind {
                        PatKind::Slice([], None, []) => true,
                        PatKind::Expr(pattern) => match constants.eval_pat_expr(pattern) {
                            Some(Constant::Int(0) | Constant::Bool(false) | Constant::Char('\0') | Constant::F16(0) | Constant::F128(0)) => true,
                            Some(Constant::F32(number)) => number == 0.0,
                            Some(Constant::F64(number)) => number == 0.0,
                            _ => false,
                        },
                        _ => false,
                    })
                }
                _ => false,
            };
            empty.then_some(outer.span)
        };
        let candidate = || {
            let (span, receiver, arguments) = match expr.kind {
                ExprKind::MethodCall(segment, receiver, arguments, _) => Some((segment.ident.span.to(expr.span.shrink_to_hi()), receiver, arguments)),
                ExprKind::Call(_, [receiver, arguments @ ..]) => Some((expr.span, receiver, arguments)),
                _ => None,
            }?;
            let method = fn_def_id(cx, expr)?;
            let fallback = *self.methods.get(&method)?;
            (!expanded_externally(cx, expr.span)).then_some(())?;
            let (tcx, typeck) = (cx.tcx, cx.typeck_results());
            let held = typeck.expr_ty(expr);
            let option = typeck.expr_ty(receiver).peel_refs().is_diag_item(cx, sym::Option);
            let textual = self.textual(cx, held);
            let sentinel = option && (held.is_numeric() || held.is_bool() || held.is_char() || matches!(held.kind(), ty::Ref(_, content, Mutability::Not) if content.is_slice()));
            let empty = (textual || sentinel)
                && match (fallback, arguments.first()) {
                    (Fallback::Default, _) => true,
                    (Fallback::Value, Some(value)) => self.empty(cx, value),
                    (Fallback::Producer, Some(Expr { kind: ExprKind::Closure(closure), .. })) => self.empty(cx, tcx.hir_body(closure.body).value),
                    (Fallback::Producer, Some(producer)) => is_default_equivalent_call(cx, producer, None),
                    (Fallback::Value | Fallback::Producer, None) => false,
                };
            empty.then(|| (span, tcx.item_name(method), held, option, textual, sentinel))
        };
        if let Some((span, method, held, option, textual, sentinel)) = candidate() {
            let foreign = |owner: DefId| !owner.is_local() && !STDLIB_STABLE_CRATES.contains(&cx.tcx.crate_name(owner.krate));
            if textual
                && let site = get_expr_use_site(cx.tcx, cx.typeck_results(), expr.span.ctxt(), expr).use_node(cx)
                && (site.is_recv() || !matches!(site.defined_ty(cx), Some(DefinedTy::Mir { def_site_def_id: Some(owner), .. }) if foreign(owner)))
            {
                let (absent, container) = if option { ("None", "Option") } else { ("Err", "Result") };
                emit(cx, EMPTY_STRING_DEFAULT, expr.hir_id, span, with_forced_trimmed_paths!(format!("`{method}` stands an empty `{held}` in for `{absent}`")), |diag| {
                    diag.help(format!("keep the `{container}` through to its reader, or match on it to choose the foreign call"));
                });
            } else if sentinel && let Some(test) = tested(held) {
                emit(cx, SENTINEL_DEFAULT, expr.hir_id, span, with_forced_trimmed_paths!(format!("`{method}` replaces `None` with a `{held}` default tested immediately")), |diag| {
                    diag.span_note(test, "tested here");
                    diag.help("test the `Option` with `is_none_or`, `is_some_and`, or a `match`, so a `Some` holding the default stays distinct from `None`");
                });
            }
        }
    }
}
