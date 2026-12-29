use std::os::unix::net::UnixListener;

use fs_err::os::unix::fs::symlink;
use serde::Deserialize;

use crate::support::Failure;
use crate::support::boat::ID;
use crate::support::setup::Setup;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, PartialEq, Eq, Deserialize)]
struct Completion {
    reattached: bool,
    retried: bool,
    exit_code: u8,
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn disconnected() -> Result<Setup, Failure> {
    let setup = Setup::started()?;
    symlink(concat!(env!("CARGO_MANIFEST_DIR"), "/fixtures/disconnect-ssh"), setup.scratch.path("bin/ssh"))?;
    Ok(setup)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn a_stale_control_socket_is_removed_without_asking_ssh_to_expand_its_path() -> Result<(), Failure> {
    let setup = disconnected()?;
    let socket = setup.scratch.path("control").join(ID);
    let _listener = UnixListener::bind(&socket)?;
    let script = "mkdir -p ignored; printf 'once\\n' >>ignored/executions; printf 'recovered\\n'";
    let ran = setup.run_with(|call| call.args(["run", "--sh", script]).env("SSH_DISCONNECT", "mux"))?.exits(0);
    let record = setup.record::<Completion>()?;
    assert_eq!(record, Completion { reattached: false, retried: true, exit_code: 0 });
    assert_eq!((ran.0.stdout.as_slice(), fs_err::read_to_string(setup.sandbox().join("ignored/executions"))?), (b"recovered\n".as_slice(), "once\n".to_owned()));
    let calls = fs_err::read_to_string(setup.scratch.path("calls"))?;
    assert_eq!((fs_err::exists(socket)?, calls.split_ascii_whitespace().find(|&word| word == "-G")), (false, None), "{calls}");
    Ok(())
}

#[test]
fn reconnect_replays_only_missing_bytes_and_returns_the_original_exit_and_patch() -> Result<(), Failure> {
    let setup = disconnected()?;
    let script = "mkdir -p ignored; printf 'once\\n' >>ignored/executions; printf 'delivered\\n' >a.txt; \
                  python3 -c 'import sys; sys.stderr.buffer.write(bytes(range(128, 256)) * 2); sys.stdout.buffer.write(bytes(range(256)) * 2)'; exit 37";
    let ran = setup.run_with(|call| call.args(["run", "--sh", script]).env("SSH_DISCONNECT", "replay"))?.exits(37);
    let stderr = ran.0.stderr.iter().copied().filter(|byte| !byte.is_ascii()).collect::<Vec<_>>();
    assert_eq!((ran.0.stdout, stderr), ((0..=u8::MAX).collect::<Vec<_>>().repeat(2), (128..=u8::MAX).collect::<Vec<_>>().repeat(2)));
    let completion = setup.record::<Completion>()?;
    assert_eq!(completion, Completion { reattached: true, retried: false, exit_code: 37 });
    assert_eq!((fs_err::read_to_string(setup.sandbox().join("ignored/executions"))?, fs_err::read_to_string(setup.repo.join("a.txt"))?), ("once\n".to_owned(), "delivered\n".to_owned()));
    Ok(())
}

#[test]
fn a_lost_run_reports_the_refusal_and_does_not_execute_again() -> Result<(), Failure> {
    let setup = disconnected()?;
    let script = "mkdir -p ignored; printf 'once\\n' >>ignored/executions; printf 'undelivered\\n' >a.txt; printf 'begin command\\n'";
    let held = fs_err::read(setup.repo.join("a.txt"))?;
    setup.run_with(|call| call.args(["--json", "run", "--sh", script]).env("SSH_DISCONNECT", "lost"))?.fails("run_failed")?;
    assert_eq!((fs_err::read_to_string(setup.sandbox().join("ignored/executions"))?, fs_err::read(setup.repo.join("a.txt"))?), ("once\n".to_owned(), held));
    Ok(())
}
