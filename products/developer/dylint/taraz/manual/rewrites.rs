use core::iter;
use core::ops::ControlFlow;

use clippy_utils::res::{MaybeDef as _, MaybeResPath as _};
use clippy_utils::ty::{get_iterator_item_ty, implements_trait};
use clippy_utils::usage::local_used_after_expr;
use clippy_utils::visitors::for_each_expr_without_closures;
use clippy_utils::{fn_def_id, sym};
use rustc_attr_ir::lang_items::LangItem;
use rustc_hir::def_id::DefId;
use rustc_hir::{Expr, ExprKind, HirId, PatKind};
use rustc_hir_typeck::expr_use_visitor::{Delegate, ExprUseVisitor, PlaceBase, PlaceWithHirId};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::mir::FakeReadCause;
use rustc_middle::ty;

use crate::bodies::receiver_and_arguments;
use crate::template::{Rewrite, Templates, compile};
use crate::types::{collects_vec, signature, uses_global_allocator};

// --- [CONSTANTS] -----------------------------------------------------------------------

macro_rules! rewrites {
    (@when) => { None };
    (@when $when:path) => { Some($when) };
    ($($lint:ident: $description:literal { $($message:literal ($($hole:ident $(: $($held:path)|+)?),+) [$($before:expr),+ $(,)?] $(if $when:path)? => $after:expr;)+ })+) => {
        lint!(|tcx, shared| Pass { templates: Templates = compile::templates(tcx, shared.msrv, REWRITES) }; $($lint: $description),+);

        static REWRITES: &[Rewrite] = &[$($(Rewrite {
            lint: $lint,
            message: $message,
            holes: &[$((stringify!($hole), &[$($(stringify!($held)),+)?])),+],
            before: &[$(stringify!($before)),+],
            after: stringify!($after),
            when: rewrites!(@when $($when)?),
        }),+),+];
    };
}

rewrites! {
    MANUAL_BOOL_TOGGLE: "`x = !x` and `x ^= true` assignments negating the `bool` they write" {
        "assignment negates `{flag}` by hand" (flag: bool) [flag = !flag, flag ^= true] => <bool>::toggle(&mut flag);
    }
    MANUAL_FROM_UTF8_LOSSY_OWNED: "`String::from_utf8_lossy(&bytes)` converted to an owned `String` when nothing reads the buffer afterwards" {
        "lossy decoding copies `{bytes}`, which nothing reads afterwards" (bytes: alloc::vec::Vec) [
            alloc::string::String::from_utf8_lossy(&bytes).into_owned(),
            alloc::string::String::from_utf8_lossy(&bytes).to_string(),
            alloc::string::String::from_utf8_lossy(&bytes).to_owned(),
            alloc::string::String::from_utf8_lossy(&bytes).into(),
        ] if last_read => ::std::string::String::from_utf8_lossy_owned(bytes);
    }
    MANUAL_MAP_OR_DEFAULT: "`Option::map_or_else` calls building an empty `Vec` or calling `Default::default` for `None`" {
        "`map_or_else` names the constructor of a default value" (value: core::option::Option, map) [
            value.map_or_else(alloc::vec::Vec::new, map),
            value.map_or_else(core::default::Default::default, map),
        ] if typed => value.map_or_default(map);
    }
    MANUAL_PATH_IS_EMPTY: "`as_os_str().is_empty()` on a `Path` or `PathBuf`" {
        "path emptiness is tested through `OsStr`" (path: std::path::Path) [path.as_os_str().is_empty()] => ::std::path::Path::is_empty(&path);
    }
    MANUAL_RETAIN_BACK: "`pop_front` loops and `drain` calls keeping the last `n` elements of a `VecDeque`" {
        "`{deque}` drops front elements by hand to keep its last `{kept}`" (deque: alloc::collections::VecDeque, kept: usize) [
            while deque.len() > kept { deque.pop_front(); },
            while deque.len() > kept && deque.pop_front().is_some() {},
            loop { if deque.len() <= kept { break } deque.pop_front(); },
            for _ in kept..deque.len() { deque.pop_front(); },
            for _ in 0..deque.len().saturating_sub(kept) { deque.pop_front(); },
            deque.drain(..deque.len().saturating_sub(kept)),
        ] => ::std::collections::VecDeque::retain_back(&mut deque, kept);
    }
    MANUAL_SERIALIZATION: "compact and pretty JSON serialized to a `String` only to take its bytes" {
        "JSON serialization builds a string only to take its bytes" (value)
            [alloc::string::String::into_bytes(serde_json::to_string(value)?)] => serde_json::to_vec(value)?;
        "JSON serialization builds a string only to take its bytes" (value)
            [core::result::Result::map(serde_json::to_string(value), alloc::string::String::into_bytes)] => serde_json::to_vec(value);
        "JSON serialization builds a string only to take its bytes" (value)
            [alloc::string::String::into_bytes(serde_json::to_string_pretty(value)?)] => serde_json::to_vec_pretty(value)?;
        "JSON serialization builds a string only to take its bytes" (value)
            [core::result::Result::map(serde_json::to_string_pretty(value), alloc::string::String::into_bytes)] => serde_json::to_vec_pretty(value);
    }
    MANUAL_SET_OPERATOR: "`intersection`, `union`, `difference`, and `symmetric_difference` chains collected into the set their operator returns" {
        "`intersection` collects a set by hand" (set: alloc::collections::BTreeSet | std::collections::HashSet, other: alloc::collections::BTreeSet | std::collections::HashSet)
            [set.intersection(other).cloned().collect(), set.intersection(other).copied().collect()] if same_set => &set & &other;
        "`union` collects a set by hand" (set: alloc::collections::BTreeSet | std::collections::HashSet, other: alloc::collections::BTreeSet | std::collections::HashSet)
            [set.union(other).cloned().collect(), set.union(other).copied().collect()] if same_set => &set | &other;
        "`difference` collects a set by hand" (set: alloc::collections::BTreeSet | std::collections::HashSet, other: alloc::collections::BTreeSet | std::collections::HashSet)
            [set.difference(other).cloned().collect(), set.difference(other).copied().collect()] if same_set => &set - &other;
        "`symmetric_difference` collects a set by hand" (set: alloc::collections::BTreeSet | std::collections::HashSet, other: alloc::collections::BTreeSet | std::collections::HashSet)
            [set.symmetric_difference(other).cloned().collect(), set.symmetric_difference(other).copied().collect()] if same_set => &set ^ &other;
    }
    MANUAL_VEC_FROM_FN: "`(0..n).map(f).collect::<Vec<_>>()` building a `Vec` from each index" {
        "`(0..{length}).map(..).collect()` builds a `Vec` from each index" (length: usize, producer) [(0..length).map(producer).collect()] if indexed => ::std::vec::Vec::from_fn(length, producer);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Borrows {
    local: HirId,
    expected: HirId,
    found: bool,
    others: bool,
}

impl<'tcx> Delegate<'tcx> for Borrows {
    fn consume(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn use_cloned(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn borrow(&mut self, place_with_id: &PlaceWithHirId<'tcx>, _: HirId, _: ty::BorrowKind) {
        if matches!(place_with_id.place.base, PlaceBase::Local(local) if local == self.local) {
            self.found |= place_with_id.hir_id == self.expected;
            self.others |= place_with_id.hir_id != self.expected;
        }
    }

    fn mutate(&mut self, _: &PlaceWithHirId<'tcx>, _: HirId) {}

    fn fake_read(&mut self, _: &PlaceWithHirId<'tcx>, _: FakeReadCause, _: HirId) {}
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn last_read<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>, holes: &[&'tcx Expr<'tcx>]) -> bool {
    let typeck = cx.typeck_results();
    if let &[bytes] = holes
        && typeck.expr_ty(expr).is_lang_item(cx, LangItem::String)
        && let &ty::Adt(vector, arguments) = typeck.expr_ty(bytes).kind()
        && uses_global_allocator(cx, vector, arguments)
        && let Some(root) = iter::successors(Some(bytes), |place| match place.kind {
            ExprKind::Field(base, _) => Some(base),
            _ => None,
        })
        .skip(1)
        .try_fold(bytes, |_, base| (typeck.expr_adjustments(base).is_empty() && typeck.expr_ty(base).ty_adt_def().is_some_and(|owner| owner.destructor(cx.tcx).is_none())).then_some(base))
        && let Some(local) = root.res_local_id()
        && let owner = cx.tcx.hir_enclosing_body_owner(expr.hir_id)
        && cx.tcx.hir_enclosing_body_owner(local) == owner
        && !local_used_after_expr(cx, local, expr)
    {
        let mut borrows = Borrows { local, expected: bytes.hir_id, found: false, others: false };
        ExprUseVisitor::for_clippy(cx, owner, &mut borrows).consume_body(cx.tcx.hir_body_owned_by(owner)).into_ok();
        borrows.found && !borrows.others
    } else {
        false
    }
}

fn typed<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>, holes: &[&'tcx Expr<'tcx>]) -> bool {
    let typeck = cx.typeck_results();
    let inferred = |called: DefId| matches!(signature(cx.tcx, called).output().kind(), ty::Param(_));
    match holes {
        [_, Expr { kind: ExprKind::Closure(closure), .. }] => for_each_expr_without_closures(cx.tcx.hir_body(closure.body).value, |part| {
            if typeck.expr_ty(part) == typeck.expr_ty(expr) && fn_def_id(cx, part).is_some_and(inferred) { ControlFlow::Break(()) } else { ControlFlow::Continue(()) }
        })
        .is_none(),
        [_, map] => !matches!(typeck.expr_ty(map).kind(), &ty::FnDef(called, _) if inferred(called)),
        _ => true,
    }
}

fn same_set<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>, holes: &[&'tcx Expr<'tcx>]) -> bool {
    let typeck = cx.typeck_results();
    let collected = typeck.expr_ty(expr);
    holes.iter().all(|set| typeck.expr_ty_adjusted(set).peel_refs() == collected)
        && receiver_and_arguments(expr).and_then(|(_, cloned, _)| fn_def_id(cx, cloned)).is_some_and(|clone| {
            clone.is_diag_item(cx, sym::iter_cloned)
                || matches!(collected.kind(), ty::Adt(_, arguments) if cx.tcx.lang_items().get(LangItem::TrivialClone).is_some_and(|trivial| implements_trait(cx, arguments.type_at(0), trivial, &[])))
        })
}

fn indexed<'tcx>(cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>, holes: &[&'tcx Expr<'tcx>]) -> bool {
    !matches!(holes, [_, Expr { kind: ExprKind::Closure(closure), .. }] if matches!(cx.tcx.hir_body(closure.body).params, [parameter] if matches!(parameter.pat.kind, PatKind::Wild)))
        && receiver_and_arguments(expr)
            .and_then(|(_, mapped, _)| get_iterator_item_ty(cx, cx.typeck_results().expr_ty(mapped)))
            .is_some_and(|item| collects_vec(cx, item, cx.typeck_results().expr_ty(expr)))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) { self.templates.check(cx, expr); }
}
