use std::path::PathBuf;
use std::time::UNIX_EPOCH;

use fs_err::File;
use serde::Deserialize;

use crate::support::setup::Setup;
use crate::support::{Failure, commit, git, write};

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Deserialize)]
struct Transfer {
    pack_bytes: u64,
    full_retry: bool,
    history: String,
}

#[derive(Deserialize)]
struct Completion {
    #[serde(rename = "type")]
    frame: String,
    command_exit_code: i32,
    copy_back: CopyBack,
}

#[derive(Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
enum CopyBack {
    Conflict { files: [String; 2], applied: [String; 1], patch: PathBuf },
}

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn warm_sync_appends_objects_and_preserves_untouched_paths_and_the_callers_index() -> Result<(), Failure> {
    let setup = Setup::new("[sync]\nhistory = \"full\"\n")?;
    let repo = &setup.repo;
    let sandbox = setup.sandbox();
    git(repo, &["tag", "initial"])?;
    let sync = || setup.run(&["--json", "run"])?.succeeded().decode::<Transfer>();
    let cold = sync()?;
    let untouched = sandbox.join(".gitignore");
    File::options().write(true).open(&untouched)?.set_modified(UNIX_EPOCH)?;
    write(&repo.join("a.txt"), "after\n")?;
    git(repo, &["add", "a.txt"])?;
    let index = repo.join(".git/index");
    let staged = fs_err::read(&index)?;
    let warm = sync()?;
    let repeated = sync()?;
    let resolve = |tree| git(tree, &["rev-parse", "refs/tags/initial"]);
    assert_eq!((warm.history.as_str(), warm.full_retry, repeated.pack_bytes), ("full", false, 0));
    assert!((1..cold.pack_bytes).contains(&warm.pack_bytes), "sent {} bytes after {}", warm.pack_bytes, cold.pack_bytes);
    assert_eq!((fs_err::read(&index)?, resolve(&sandbox)?, fs_err::metadata(&untouched)?.modified()?), (staged, resolve(repo)?, UNIX_EPOCH));
    assert_eq!(fs_err::read_to_string(sandbox.join("a.txt"))?, "after\n");
    assert!(!sandbox.join("ignored/big.bin").exists());
    Ok(())
}

#[test]
fn hand_back_retains_binary_and_rename_conflicts_and_applies_the_independent_patch() -> Result<(), Failure> {
    let setup = Setup::new("[run]\npass_env = [\"CALLER_BINARY\", \"CALLER_DESTINATION\"]\n")?;
    let binary = setup.repo.join("data.bin");
    let destination = setup.repo.join("moved.txt");
    write(&binary, b"\0base")?;
    write(&setup.repo.join(".gitattributes"), "data.bin -diff\n")?;
    commit(&setup.repo, "binary base")?;

    let script =
        r#"printf '\000remote' >data.bin && printf 'remote text\n' >a.txt && mv dir/b.txt moved.txt && printf '\000local' >"$CALLER_BINARY" && printf 'local destination\n' >"$CALLER_DESTINATION""#;
    let args = ["--json", "run", "--", "sh", "-c", script];
    let Completion { frame, command_exit_code, copy_back: CopyBack::Conflict { files, applied, patch } } =
        setup.run_with(&args, |call| call.env("CALLER_BINARY", &binary).env("CALLER_DESTINATION", &destination))?.exits(122).decode()?;
    assert_eq!((frame.as_str(), command_exit_code, files.each_ref().map(String::as_str), applied.each_ref().map(String::as_str)), ("result", 0, ["data.bin", "moved.txt"], ["a.txt"]));
    assert_eq!((fs_err::read(binary)?, fs_err::read_to_string(setup.repo.join("a.txt"))?), (b"\0local".to_vec(), "remote text\n".to_owned()));
    assert_eq!(fs_err::read_to_string(destination)?, "local destination\n");
    assert_eq!(fs_err::read_to_string(setup.repo.join("dir/b.txt"))?, "two\n");
    git(&setup.sandbox(), &["apply", "--reverse", "--check", &patch.to_string_lossy()])?;
    Ok(())
}
