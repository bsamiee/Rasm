use core::num::NonZero;
use core::panic::Location;
use std::os::unix::process::ExitStatusExt as _;
use std::process::Stdio;

use futures::{StreamExt as _, TryStreamExt as _, stream};
use rasm_cli::process::{Group, exited};
use tempfile::TempDir;
use tokio::time::timeout;

use super::{BOUND, GRACE, peer, pids};
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn immediately_exiting_children_can_join_owned_groups() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let directory = folder.path();
    stream::iter(0..50)
        .map(Ok)
        .try_for_each(async |attempt| {
            let mut command = rasm_testing::isolated("/usr/bin/true", directory);
            command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
            let mut child = Group::spawn(command, GRACE)?;
            assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(0), "fast child {attempt}");
            Ok(())
        })
        .await
}

#[tokio::test]
async fn dropping_group_ends_child_and_grandchild() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), "tree");
    command.stdout(Stdio::piped()).stdin(Stdio::null());
    let mut child = Group::spawn(command, GRACE)?;
    let leader = child.id().and_then(NonZero::new).ok_or(Location::caller())?;
    let [reported, grandchild] = pids(child.stdout().take().ok_or(Location::caller())?).await?;
    assert_eq!(reported, leader);
    assert_ne!(grandchild, leader);
    drop(child);
    let (leader_exit, grandchild_exit) = timeout(BOUND, async { tokio::join!(exited(leader), exited(grandchild)) }).await?;
    leader_exit?;
    grandchild_exit?;
    Ok(())
}

#[tokio::test]
async fn killing_owner_process_ends_orphaned_tree() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut owner = peer(folder.path(), "owner").stdin(Stdio::null()).stdout(Stdio::piped()).spawn()?;
    let owner_pid = owner.id().and_then(NonZero::new).ok_or(Location::caller())?;
    let [leader, grandchild] = pids(owner.stdout.take().ok_or(Location::caller())?).await?;
    assert_ne!(leader, owner_pid);
    assert_ne!(grandchild, leader);
    owner.start_kill()?;
    let status = timeout(BOUND, owner.wait()).await??;
    assert_eq!(status.signal(), Some(nix::libc::SIGKILL));
    let (leader_exit, grandchild_exit) = timeout(BOUND, async { tokio::join!(exited(leader), exited(grandchild)) }).await?;
    leader_exit?;
    grandchild_exit?;
    Ok(())
}
