use core::num::NonZero;
use std::os::unix::process::ExitStatusExt as _;
use std::process::Stdio;

use futures::{StreamExt as _, TryFutureExt as _, TryStreamExt as _, stream};
use rasm_process::{exited, grouped};
use tempfile::TempDir;
use tokio::process::Command;
use tokio::time::timeout;

use crate::{BOUND, Failure, GRACE, Missing, peer, pids};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn immediately_exiting_children_can_join_owned_groups() -> Result<(), Failure> {
    stream::iter(0..50)
        .map(|attempt| grouped(Command::new("/usr/bin/true"), GRACE).map(|child| (attempt, child)).map_err(Failure::from))
        .try_for_each(async |(attempt, mut child)| {
            timeout(BOUND, child.wait().map_err(Failure::from)).await.map_err(Failure::from).flatten().map(|status| assert_eq!(status.code(), Some(0), "fast child {attempt}"))
        })
        .await
}

#[tokio::test]
async fn dropping_group_ends_child_and_grandchild() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), "tree");
    command.stdout(Stdio::piped()).stdin(Stdio::null());
    let mut child = grouped(command, GRACE)?;
    let leader = child.id().and_then(NonZero::new).ok_or(Failure::Missing(Missing::LeaderPid))?;
    let [reported, grandchild] = pids(child.stdout().take().ok_or(Failure::Missing(Missing::Stdout))?).await?;
    assert_eq!(reported, leader);
    assert_ne!(grandchild, leader);
    drop(child);
    let (first, second) = timeout(BOUND, async { tokio::join!(exited(leader), exited(grandchild)) }).await?;
    first?;
    second?;
    Ok(())
}

#[tokio::test]
async fn killing_owner_process_ends_orphaned_tree() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut owner = peer(folder.path(), "owner").stdin(Stdio::null()).stdout(Stdio::piped()).spawn()?;
    let owner_pid = owner.id().and_then(NonZero::new).ok_or(Failure::Missing(Missing::OwnerPid))?;
    let [leader, grandchild] = pids(owner.stdout.take().ok_or(Failure::Missing(Missing::Stdout))?).await?;
    assert_ne!(leader, owner_pid);
    assert_ne!(grandchild, leader);
    owner.start_kill()?;
    let status = timeout(BOUND, owner.wait()).await??;
    assert_eq!(status.signal(), Some(nix::libc::SIGKILL));
    let (first, second) = timeout(BOUND, async { tokio::join!(exited(leader), exited(grandchild)) }).await?;
    first?;
    second?;
    Ok(())
}
