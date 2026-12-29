use clippy_utils::consts::{ConstEvalCtxt, Constant};
use clippy_utils::paths::{PathNS, find_crates};
use clippy_utils::res::MaybeDef as _;
use clippy_utils::{expr_or_init, fn_def_id, peel_hir_expr_while, sym};
use rustc_attr_ir::lang_items::LangItem;
use rustc_data_structures::fx::FxHashSet;
use rustc_hir::def_id::DefId;
use rustc_hir::{CoroutineDesugaring, CoroutineKind, Expr};
use rustc_lint::{LateContext, LateLintPass};
use rustc_middle::ty::{self, Ty};
use rustc_span::{Span, Symbol};

use crate::bodies::receiver_and_arguments;
use crate::definitions::{associated_trait, item_path, path, paths};
use crate::report::emit;
use crate::types::{is_text, result_parts};

// --- [COMPOSITION] ---------------------------------------------------------------------

lint!(|tcx, _| Pass {
    calls: FxHashSet<DefId> = paths(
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
    owners: FxHashSet<DefId> = find_crates(tcx, Symbol::intern("fs_err")).iter().copied().chain(tcx.get_diagnostic_item(sym::File).map(|file| tcx.parent(file))).collect(),
    transfers: FxHashSet<DefId> = paths(tcx, PathNS::Value, &["std::io::read_to_string", "std::io::copy"]),
    lookup: Option<DefId> = path(tcx, PathNS::Value, "std::net::ToSocketAddrs::to_socket_addrs"),

    streams: FxHashSet<DefId> = [sym::IoRead, sym::IoWrite, sym::IoBufRead, sym::IoSeek].into_iter().filter_map(|blocking| tcx.get_diagnostic_item(blocking)).collect(),
    handles: FxHashSet<DefId> = paths(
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
    forwarders: FxHashSet<DefId> = paths(
        tcx,
        PathNS::Type,
        &["std::io::BufReader", "std::io::BufWriter", "std::io::LineWriter", "std::io::Take", "std::io::Chain", "std::io::Bytes", "std::io::Lines", "std::io::Split"],
    ),

    reported: FxHashSet<Span>,
}; BLOCKING_CALL_IN_ASYNC: "blocking `std`, `fs_err`, `futures`, and `tokio` calls inside an async body");

impl Pass {
    fn blocking_handle<'tcx>(&self, cx: &LateContext<'tcx>, held: Ty<'tcx>) -> bool {
        match held.peel_refs().kind() {
            ty::Adt(owner, _) if self.handles.contains(&owner.did()) => true,
            ty::Adt(owner, arguments) if owner.is_box() || owner.is_diag_item(cx, sym::Arc) => self.blocking_handle(cx, arguments.type_at(0)),
            ty::Adt(owner, arguments) if self.forwarders.contains(&owner.did()) => arguments.types().any(|inner| self.blocking_handle(cx, inner)),
            _ => false,
        }
    }
}

impl<'tcx> LateLintPass<'tcx> for Pass {
    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let typeck = cx.typeck_results();
        let blocking = |operand: &Expr<'_>| self.blocking_handle(cx, typeck.expr_ty_adjusted(operand));
        if let Some(callee) = fn_def_id(cx, expr)
            && let Some(body) = cx.enclosing_body
            && let Some(CoroutineKind::Desugared(CoroutineDesugaring::Async | CoroutineDesugaring::AsyncGen, _)) = cx.tcx.coroutine_kind(cx.tcx.hir_body_owner_def_id(body))
            && let parent = associated_trait(cx.tcx, callee).unwrap_or_else(|| cx.tcx.parent(callee))
            && match receiver_and_arguments(expr) {
                _ if self.calls.contains(&callee) || self.owners.contains(&parent) => true,
                Some((_, first, rest)) if self.transfers.contains(&callee) => blocking(first) || rest.iter().any(blocking),
                Some((_, operand, _)) if self.lookup == Some(callee) => {
                    let address = typeck.expr_ty_adjusted(operand).peel_refs();
                    is_text(cx, address) || matches!(address.kind(), ty::Tuple(items) if matches!(items.as_slice(), [host, _] if is_text(cx, *host)))
                }
                Some((_, operand, _)) if self.streams.contains(&parent) && result_parts(cx, typeck.expr_ty(expr)).is_some() => blocking(operand),
                Some((_, operand, _)) if parent.is_lang_item(cx, LangItem::Iterator) && matches!(cx.tcx.item_name(callee), sym::next | sym::count | sym::collect | sym::fold | sym::for_each) =>
                    blocking(peel_hir_expr_while(operand, |part| {
                        let taken = expr_or_init(cx, part);
                        let method = fn_def_id(cx, taken)?;
                        match receiver_and_arguments(taken)? {
                            (_, source, [limit])
                                if cx.tcx.trait_of_assoc(method).is_lang_item(cx, LangItem::Iterator)
                                    && cx.tcx.item_name(method) == sym::take
                                    && matches!(ConstEvalCtxt::new(cx).eval(limit), Some(Constant::Int(1..))) =>
                                Some(source),
                            _ => None,
                        }
                    })),
                _ => false,
            }
            && let span = expr.span.source_callsite()
            && (!expr.span.from_expansion() || self.reported.insert(span))
        {
            emit(cx, BLOCKING_CALL_IN_ASYNC, expr.hir_id, span, format!("blocking call to `{}` in async body", item_path(cx, callee)), |diag| {
                diag.help("use an async operation or run the call on the runtime's blocking pool");
            });
        }
    }
}
