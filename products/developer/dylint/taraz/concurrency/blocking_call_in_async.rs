use core::iter;

use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::paths::{PathNS, find_crates};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::{expr_or_init, fn_def_id, peel_hir_expr_while, sym};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{CoroutineDesugaring, CoroutineKind, Expr, ExprKind};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, Ty, TyCtxt};
use rustc_span::{Span, Symbol};

use crate::{Shared, associated_trait, emit, item_path, path, paths, result_parts};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Pass {
    calls: FxHashSet<DefId>,
    owners: FxHashSet<DefId>,
    transfers: FxHashSet<DefId>,
    lookup: Option<DefId>,
    streams: FxHashSet<DefId>,
    consumers: FxHashSet<DefId>,
    take: Option<DefId>,
    handles: FxHashSet<DefId>,
    forwarders: FxHashSet<DefId>,
    reported: FxHashSet<Span>,
}

lint!(Pass; BLOCKING_CALL_IN_ASYNC: "blocking `std`, `fs_err`, `futures`, and `tokio` calls inside an async body");

impl Pass {
    pub(crate) fn new(tcx: TyCtxt<'_>, _: &Shared) -> Self {
        Self {
            calls: paths(
                tcx,
                PathNS::Value,
                &[
                    "std::thread::sleep",
                    "std::thread::park",
                    "std::thread::park_timeout",
                    "std::thread::scope",
                    "std::thread::JoinHandle::join",
                    "std::thread::ScopedJoinHandle::join",
                    "std::sync::Barrier::wait",
                    "std::sync::nonpoison::Condvar::wait",
                    "std::sync::nonpoison::Condvar::wait_while",
                    "std::sync::nonpoison::Condvar::wait_timeout",
                    "std::sync::nonpoison::Condvar::wait_timeout_while",
                    "std::sync::mpsc::Receiver::recv",
                    "std::sync::mpsc::Receiver::recv_timeout",
                    "std::sync::mpsc::SyncSender::send",
                    "std::fs::File::sync_all",
                    "std::fs::File::sync_data",
                    "std::fs::File::set_len",
                    "std::fs::File::lock",
                    "fs_err::read_dir",
                    "fs_err::File::open",
                    "fs_err::File::create",
                    "fs_err::File::create_new",
                    "fs_err::File::sync_all",
                    "fs_err::File::sync_data",
                    "fs_err::File::set_len",
                    "fs_err::File::metadata",
                    "fs_err::File::try_clone",
                    "fs_err::File::set_permissions",
                    "fs_err::File::set_times",
                    "fs_err::File::set_modified",
                    "fs_err::File::lock",
                    "fs_err::File::lock_shared",
                    "fs_err::File::unlock",
                    "fs_err::OpenOptions::open",
                    "fs_err::PathExt::fs_err_try_exists",
                    "fs_err::PathExt::fs_err_metadata",
                    "fs_err::PathExt::fs_err_symlink_metadata",
                    "fs_err::PathExt::fs_err_canonicalize",
                    "fs_err::PathExt::fs_err_read_link",
                    "fs_err::PathExt::fs_err_read_dir",
                    "std::io::Stdin::read_line",
                    "std::io::Stdin::lines",
                    "std::io::Stdin::lock",
                    "std::io::Stdout::lock",
                    "std::io::Stderr::lock",
                    "std::net::TcpStream::connect",
                    "std::net::TcpStream::connect_timeout",
                    "std::net::TcpListener::accept",
                    "std::net::UdpSocket::recv",
                    "std::net::UdpSocket::recv_from",
                    "std::net::UdpSocket::send",
                    "std::net::UdpSocket::send_to",
                    "std::process::Command::output",
                    "std::process::Command::status",
                    "std::process::Child::wait",
                    "std::process::Child::wait_with_output",
                    "futures::executor::block_on",
                    "tokio::runtime::Runtime::block_on",
                    "tokio::runtime::Handle::block_on",
                    "tokio::sync::Mutex::blocking_lock",
                    "tokio::sync::Mutex::blocking_lock_owned",
                    "tokio::sync::RwLock::blocking_read",
                    "tokio::sync::RwLock::blocking_write",
                    "tokio::sync::mpsc::Sender::blocking_send",
                    "tokio::sync::mpsc::Receiver::blocking_recv",
                    "tokio::sync::mpsc::Receiver::blocking_recv_many",
                    "tokio::sync::mpsc::UnboundedReceiver::blocking_recv",
                    "tokio::sync::mpsc::UnboundedReceiver::blocking_recv_many",
                    "tokio::sync::oneshot::Receiver::blocking_recv",
                    "tokio::sync::broadcast::Receiver::blocking_recv",
                ],
            ),
            owners: find_crates(tcx, Symbol::intern("fs_err")).iter().copied().chain(tcx.get_diagnostic_item(sym::File).map(|file| tcx.parent(file))).collect(),
            transfers: paths(tcx, PathNS::Value, &["std::io::read_to_string", "std::io::copy"]),
            lookup: path(tcx, PathNS::Value, "std::net::ToSocketAddrs::to_socket_addrs"),
            streams: [sym::IoRead, sym::IoWrite, sym::IoBufRead, sym::IoSeek].into_iter().filter_map(|blocking| tcx.get_diagnostic_item(blocking)).collect(),
            consumers: paths(
                tcx,
                PathNS::Value,
                &["core::iter::Iterator::next", "core::iter::Iterator::count", "core::iter::Iterator::collect", "core::iter::Iterator::fold", "core::iter::Iterator::for_each"],
            ),
            take: path(tcx, PathNS::Value, "core::iter::Iterator::take"),
            handles: paths(
                tcx,
                PathNS::Type,
                &[
                    "fs_err::File",
                    "std::io::Stdin",
                    "std::io::StdinLock",
                    "std::io::Stdout",
                    "std::io::StdoutLock",
                    "std::io::Stderr",
                    "std::io::StderrLock",
                    "std::net::TcpStream",
                    "std::net::TcpListener",
                    "std::net::Incoming",
                    "std::net::IntoIncoming",
                    "std::net::UdpSocket",
                    "std::sync::mpsc::Iter",
                    "std::sync::mpsc::IntoIter",
                    "std::process::ChildStdin",
                    "std::process::ChildStdout",
                    "std::process::ChildStderr",
                ],
            )
            .into_iter()
            .chain(tcx.get_diagnostic_item(sym::File))
            .collect(),
            forwarders: paths(
                tcx,
                PathNS::Type,
                &["std::io::BufReader", "std::io::BufWriter", "std::io::LineWriter", "std::io::Take", "std::io::Chain", "std::io::Bytes", "std::io::Lines", "std::io::Split"],
            ),
            reported: FxHashSet::default(),
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let _: Option<()> = try {
            (matches!(expr.kind, ExprKind::MethodCall(..) | ExprKind::Call(..))
                && matches!(
                    cx.enclosing_body.and_then(|body| cx.tcx.coroutine_kind(cx.tcx.hir_body_owner_def_id(body))),
                    Some(CoroutineKind::Desugared(CoroutineDesugaring::Async | CoroutineDesugaring::AsyncGen, _))
                ))
            .then_some(())?;
            let callee = fn_def_id(cx, expr)?;
            let parent = associated_trait(cx.tcx, callee).unwrap_or_else(|| cx.tcx.parent(callee));
            let typeck = cx.typeck_results();
            let blocking_handle = |operand: &Expr<'_>| {
                let mut types = typeck.expr_ty_adjusted(operand).walk();
                iter::from_fn(|| {
                    let held = types.next()?.as_type();
                    let adt = held.and_then(Ty::ty_adt_def);
                    _ = (!held.is_some_and(Ty::is_ref) && !adt.is_some_and(|adt| adt.is_box() || adt.is_diag_item(cx, sym::Arc) || self.forwarders.contains(&adt.did())))
                        .then(|| types.skip_current_subtree());
                    Some(adt.is_some_and(|adt| self.handles.contains(&adt.did())))
                })
                .any(core::convert::identity)
            };
            let blocking = match expr.kind {
                _ if self.calls.contains(&callee) || self.owners.contains(&parent) => true,
                ExprKind::Call(_, operands) if self.transfers.contains(&callee) => operands.iter().any(blocking_handle),
                ExprKind::MethodCall(_, operand, ..) | ExprKind::Call(_, [operand]) if self.lookup == Some(callee) => {
                    let address = typeck.expr_ty_adjusted(operand).peel_refs();
                    address.is_str()
                        || address.is_lang_item(cx, LangItem::String)
                        || matches!(address.kind(), ty::Tuple(items) if matches!(items.as_slice(), [host, _] if host.peel_refs().is_str() || host.is_lang_item(cx, LangItem::String)))
                }
                ExprKind::MethodCall(_, operand, ..) | ExprKind::Call(_, [operand, ..]) if self.streams.contains(&parent) && result_parts(cx, typeck.expr_ty(expr)).is_some() =>
                    blocking_handle(operand),
                ExprKind::MethodCall(_, operand, ..) | ExprKind::Call(_, [operand, ..])
                    if parent.is_lang_item(cx, LangItem::Iterator)
                        && self.consumers.contains(&cx.tcx.opt_associated_item(callee).and_then(|item| item.trait_item_or_self().ok()).unwrap_or(callee)) =>
                    blocking_handle(peel_hir_expr_while(operand, |part| {
                        let taken = expr_or_init(cx, part);
                        match taken.kind {
                            ExprKind::MethodCall(_, source, [limit], _) | ExprKind::Call(_, [source, limit])
                                if fn_def_id(cx, taken).is_some_and(|called| self.take == Some(called)) && matches!(ConstEvalCtxt::new(cx).eval(limit), Some(Constant::Int(count)) if count != 0) =>
                                Some(source),
                            _ => None,
                        }
                    })),
                _ => false,
            };
            let span = expr.span.source_callsite();
            (blocking && (!expr.span.from_expansion() || self.reported.insert(span))).then_some(())?;
            emit(cx, BLOCKING_CALL_IN_ASYNC, expr.hir_id, span, format!("blocking call to `{}` in async body", item_path(cx, callee)), |diag| {
                diag.help("use an async operation or run the call on the runtime's blocking pool");
            });
        };
    }
}
