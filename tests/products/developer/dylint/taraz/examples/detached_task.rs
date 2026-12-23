#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, single_reader, statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use std::thread;

use tokio::task::{JoinError, JoinHandle, JoinSet};
use tokio_util::task::{AbortOnDropHandle, TaskTracker};

// --- [TYPES] ---------------------------------------------------------------------------

struct Worker {
    task: JoinHandle<u64>,
    guard: AbortOnDropHandle<u64>,
}

struct Releaser;

impl Drop for Releaser {
    fn drop(&mut self) { tokio::spawn(async {}); } //~ detached_task
}

// --- [OPERATIONS] ----------------------------------------------------------------------

macro_rules! spawned {
    ($work:expr) => {
        tokio::spawn($work);
    };
}

// --- [UNREAD_HANDLES]

fn statement() { tokio::spawn(async {}); } //~ detached_task

fn local_statement() {
    let state = std::rc::Rc::new(());
    tokio::task::spawn_local(async move { black_box(state) }); //~ detached_task
}

fn runtime_statement(runtime: &tokio::runtime::Runtime) { runtime.spawn(async {}); } //~ detached_task

fn unread() { let _worker = thread::spawn(|| 1_i32); } //~ detached_task

async fn threaded() { let _worker = thread::spawn(|| 1_i32); } //~ detached_task

fn dropped() { drop(tokio::spawn(async {})); } //~ detached_task

async fn closure_unread() {
    [0_u8]
        .into_iter()
        .map(|_| {
            let _worker = thread::spawn(|| 1_u8); //~ detached_task
        })
        .for_each(drop);
}

fn expanded() {
    spawned!(async {}); //~ detached_task
}

// --- [HANDLE_INSPECTION]

fn finished() -> bool { tokio::spawn(async {}).is_finished() } //~ detached_task

fn inspected() -> (bool, tokio::task::Id) {
    let worker = tokio::spawn(async {}); //~ detached_task
    (JoinHandle::is_finished(&worker), worker.id())
}

fn borrowed_without_join() {
    let worker = thread::spawn(|| 1_i32); //~ detached_task
    black_box(worker.thread());
    black_box(&worker);
}

fn observed_temporary() -> bool { JoinHandle::is_finished(&tokio::spawn(async {})) } //~ detached_task

async fn observed_then_joined() -> Result<(), JoinError> {
    let worker = tokio::spawn(async {});
    black_box(worker.is_finished());
    worker.await
}

async fn borrowed_then_joined() -> Result<(), JoinError> {
    let mut worker = tokio::spawn(async {});
    (&mut worker).await
}

async fn kept_abort() -> Result<(), JoinError> {
    let task = tokio::spawn(async {});
    let _abort = task.abort_handle();
    task.await
}

async fn deferred(fast: bool) -> Result<u64, JoinError> {
    let task;
    if fast {
        task = tokio::spawn(async { 3 });
    } else {
        task = tokio::spawn(async { 4 });
    }
    task.await
}

// --- [OWNERSHIP]

fn detached_by_path(set: &mut JoinSet<u64>) { JoinSet::detach_all(set); } //~ detached_task

fn detached(set: &mut JoinSet<u64>) { set.detach_all(); } //~ detached_task

fn restart(worker: &mut Worker) { worker.task = tokio::spawn(async { 2 }); }

fn rearm(worker: &mut Worker) { worker.guard = AbortOnDropHandle::new(tokio::spawn(async { 4 })); }

// --- [TRACKERS]

fn tracked(tracker: &TaskTracker) { tracker.spawn(async {}); }

fn tracked_path(tracker: &TaskTracker) { TaskTracker::spawn(tracker, async {}); }

fn tracked_future(tracker: &TaskTracker) { tokio::spawn(tracker.track_future(async {})); }

fn temporary_tracker() {
    TaskTracker::new().spawn(async {}); //~ detached_task
    tokio::spawn(TaskTracker::new().track_future(async {})); //~ detached_task
}

fn replaced_tracked(tracker: &TaskTracker) {
    let mut worker = Worker { task: tracker.spawn(async { 1 }), guard: AbortOnDropHandle::new(tracker.spawn(async { 1 })) };
    worker.task = tracker.spawn(async { 2 });
    black_box(worker);
}

fn bound_tracked(tracker: &TaskTracker) {
    let task = tracker.spawn(async {});
    drop(task);
}

fn untracked(tracker: &TaskTracker) {
    ignored_tracker(tracker); //~ detached_task
    ignored_future(tracker.track_future(async {})); //~ detached_task
}

fn ignored_tracker(tracker: &TaskTracker) -> JoinHandle<()> {
    black_box(tracker);
    tokio::spawn(async {})
}

fn ignored_future<F>(future: F) -> JoinHandle<()>
where F: Future + Send + 'static {
    drop(future);
    tokio::spawn(async {})
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main]
async fn main() {
    let tracker = TaskTracker::new();
    let mut worker = Worker { task: tokio::spawn(async { 1 }), guard: AbortOnDropHandle::new(tokio::spawn(async { 1 })) };
    statement();
    unread();
    threaded().await;
    dropped();
    expanded();
    detached(&mut JoinSet::new());
    detached_by_path(&mut JoinSet::new());
    tracked(&tracker);
    tracked_path(&tracker);
    tracked_future(&tracker);
    temporary_tracker();
    bound_tracked(&tracker);
    restart(&mut worker);
    rearm(&mut worker);
    drop(Releaser);
    local_statement();
    replaced_tracked(&tracker);
    untracked(&tracker);
    closure_unread().await;
    borrowed_without_join();
    black_box(&tokio::runtime::Runtime::new().as_ref().map(runtime_statement));
    tracker.close();
    tracker.wait().await;
    black_box(&(finished(), inspected(), observed_then_joined().await, kept_abort().await, deferred(true).await, worker.task.await, worker.guard.await));
    black_box(&(observed_temporary(), borrowed_then_joined().await));
}
