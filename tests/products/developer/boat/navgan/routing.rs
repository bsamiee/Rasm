use std::io;
use std::os::unix::fs::symlink;
use std::process::Command;

use rstest::rstest;

use crate::support::Failure;
use crate::support::setup::{Ran, Setup};

// --- [FIXTURES] ------------------------------------------------------------------------

fn linked(setup: &Setup, name: &str, script: &str) -> io::Result<Command> {
    let links = setup.scratch.path("links");
    let called = links.join(name);
    setup.scratch.tool(name, script)?;
    fs_err::create_dir(&links)?;
    symlink(env!("CARGO_BIN_FILE_NAVGAN"), &called)?;
    let mut command = setup.command(&called.to_string_lossy())?;
    command.env("PATH", setup.scratch.search(Some(&links))?).env("BOATPARTY_ROUTE", "1");
    Ok(command)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn a_local_prefix_skips_option_values_and_runs_without_a_sandbox() -> Result<(), Failure> {
    let setup = Setup::new("[run]\nlocal = [\"render format\"]\n")?;
    let mut command = linked(&setup, "render", "printf '%s\\n' \"${BOATPARTY_MEMBER-local}\" \"$@\"")?;
    let ran = Ran(command.args(["--color", "never", "format"]).output()?).succeeded();
    assert_eq!(ran.0.stdout, b"local\n--color\nnever\nformat\n");
    assert!(setup.boat.world().requests.is_empty(), "a local prefix contacted Boat");
    Ok(())
}

#[rstest]
#[case::remote_success("0", 9)]
#[case::remote_failure("7", 7)]
fn a_link_applies_changes_before_its_hand_back_and_keeps_the_first_failure(#[case] remote_status: &str, #[case] status: i32) -> Result<(), Failure> {
    let setup = Setup::new("")?;
    let script = r#"
case ${BOATPARTY_HAND_BACK-} in
  '') printf '%s\n' "$1"; cat a.txt; exit 9 ;;
  *) printf 'delivery "two words"\n' >"$BOATPARTY_HAND_BACK"; printf 'returned\n' >a.txt; exit "$1" ;;
esac"#;
    let ran = Ran(linked(&setup, "delivery", script)?.arg(remote_status).output()?).exits(status);
    assert_eq!(ran.0.stdout, b"two words\nreturned\n");
    assert_eq!(fs_err::read_to_string(setup.repo.join("a.txt"))?, "returned\n");
    Ok(())
}
