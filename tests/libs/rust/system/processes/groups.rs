use core::num::NonZero;
use core::panic::Location;
use std::os::unix::process::ExitStatusExt as _;
use std::process::Stdio;

use futures::future::join;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use rasm_processes::{Group, exited};
use rasm_processes_tests::Mode;
use rasm_testing::process::isolated;
use tempfile::TempDir;
use tokio::process::ChildStdout;
use tokio::time::timeout;

use super::{BOUND, GRACE, greeting, peer};
use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn pids(stream: Option<ChildStdout>) -> Result<[NonZero<u32>; 2], Failure> {
    let (line, _) = greeting(stream).await?;
    let (parent, leaf) = line.trim_end().split_once(' ').ok_or(Location::caller())?;
    let pair = [parent.parse()?, leaf.parse()?];
    assert_ne!(pair[0], pair[1]);
    Ok(pair)
}

async fn exited_tree([leader, grandchild]: [NonZero<u32>; 2]) -> Result<(), Failure> {
    let (parent, leaf) = timeout(BOUND, join(exited(leader), exited(grandchild))).await?;
    parent.and(leaf).map_err(Failure::from)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[tokio::test]
async fn immediately_exiting_children_can_join_owned_groups() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let directory = folder.path();
    stream::iter(0..50)
        .map(Ok)
        .try_for_each(async |attempt| {
            let mut command = isolated("true", directory)?;
            command.stdout(Stdio::null()).stderr(Stdio::null());
            let mut child = Group::spawn(command, GRACE)?;
            assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(0), "fast child {attempt}");
            Ok(())
        })
        .await
}

#[tokio::test]
async fn dropping_group_ends_child_and_grandchild() -> Result<(), Failure> {
    let (_folder, mut command) = peer(Mode::Tree)?;
    command.stdout(Stdio::piped());
    let mut child = Group::spawn(command, GRACE)?;
    let leader = child.id().and_then(NonZero::new).ok_or(Location::caller())?;
    let tree @ [reported, _] = pids(child.stdout().take()).await?;
    assert_eq!(reported, leader);
    drop(child);
    exited_tree(tree).await
}

#[tokio::test]
async fn killing_owner_process_ends_orphaned_tree() -> Result<(), Failure> {
    let (_folder, mut command) = peer(Mode::Owner)?;
    let mut owner = command.stdout(Stdio::piped()).spawn()?;
    let owner_pid = owner.id().and_then(NonZero::new).ok_or(Location::caller())?;
    let tree @ [leader, _] = pids(owner.stdout.take()).await?;
    assert_ne!(leader, owner_pid);
    owner.start_kill()?;
    let status = timeout(BOUND, owner.wait()).await??;
    assert_eq!(status.signal(), Some(nix::libc::SIGKILL));
    exited_tree(tree).await
}
