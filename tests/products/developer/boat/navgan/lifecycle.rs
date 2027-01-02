use jiff::{SignedDuration, Timestamp};
use rasm_testing::fixtures::decoded;
use serde::Deserialize;
use serde_json::{Value, json};
use wiremock::{Request, ResponseTemplate};

use crate::support::boat::{ID, creates_sandbox};
use crate::support::setup::Setup;
use crate::support::{Failure, commit, git, write};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
struct Creation {
    #[serde(rename = "ttlSeconds")]
    ttl_seconds: u64,
    snapshots: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Renewal {
    TtlSeconds(u64),
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Activity {
    Removal {
        sandbox: String,
        commands: usize,
    },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
struct StartWindow {
    starts_free_at: i64,
}

#[derive(Deserialize)]
struct Release {
    released: bool,
}

#[derive(Debug, PartialEq, Eq, Deserialize)]
struct Sync {
    pack_route: String,
    runner_installed: bool,
}

#[derive(Debug, PartialEq, Eq, Deserialize)]
struct MemberStatus {
    services: Vec<Service>,
}

#[derive(Debug, PartialEq, Eq, Deserialize)]
struct Service {
    name: String,
    ready: bool,
    running: bool,
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn a_restoring_sandbox_takes_its_pack_over_ssh_and_rechecks_ready_services() -> Result<(), Failure> {
    let setup = Setup::new("[[service]]\nname = 'ready'\nstart = 'false'\ncheck = 'true'\n")?;
    git(&setup.repo, &["remote", "add", "origin", "git@github.com:example/app.git"])?;
    setup.boat.restoring();
    let fetches = setup.scratch.path("tmp/fetches");
    write(&fetches, b"")?;
    setup.scratch.tool(
        "git",
        r#"case " $* " in *" fetch "*) printf '%s\n' "$*" >>"$TMPDIR/fetches"; exit 97 ;; esac
PATH=${PATH#*:} exec git "$@""#,
    )?;
    let sync = setup.run(&["--json", "run", "--", "true"])?.exits(0).decode::<Sync>()?;
    assert_eq!(sync, Sync { pack_route: "ssh".to_owned(), runner_installed: true });
    let sandbox = setup.sandbox();
    assert_eq!(
        (fs_err::read_to_string(sandbox.join("a.txt"))?, git(&sandbox, &["remote", "get-url", "origin"])?, fs_err::read_to_string(fetches)?),
        (fs_err::read_to_string(setup.repo.join("a.txt"))?, "https://github.com/example/app.git".to_owned(), String::new()),
    );
    assert_eq!(setup.members::<MemberStatus>()?, [MemberStatus { services: vec![Service { name: "ready".to_owned(), ready: true, running: true }] }]);
    Ok(())
}

#[test]
fn a_day_window_refusal_stops_create_requests_until_the_provider_deadline() -> Result<(), Failure> {
    let setup = Setup::new("")?;
    setup.account("acquire_wait_seconds = 1")?;
    let delay = SignedDuration::from_hours(2);
    let refusal = json!({ "ok": false, "code": "rate_limited", "window": "day", "retryAfterSeconds": delay.as_secs() });
    setup.boat.rule(move |request| creates_sandbox(request).then(|| ResponseTemplate::new(429).set_body_json(&refusal)));
    let start = || -> Result<_, Failure> {
        setup.run(&["--json", "start"])?.fails("start_timeout")?;
        assert!(setup.scratch.settled(), "a supply helper still runs");
        Ok(decoded::<StartWindow>(&fs_err::read(setup.state_file())?)?.starts_free_at)
    };
    let began = Timestamp::now();
    let before = start()?;
    let expected = ((began + delay).as_millisecond())..=((Timestamp::now() + delay).as_millisecond());
    assert!(expected.contains(&before), "deadline {before} outside {expected:?}");

    let after = start()?;
    let creates = setup.boat.world().creates().count();
    assert_eq!((creates, after), (1, before));
    Ok(())
}

#[test]
fn release_during_preparation_retires_the_worker_after_the_command_even_if_the_project_changes() -> Result<(), Failure> {
    let setup = Setup::new("[[ensure]]\nname = 'settle'\nrun = 'settle'\n")?;
    setup
        .scratch
        .tool("settle", &format!(r#"cd "{}" && "{}" --json release >"$TMPDIR/release" && printf '[project]\nname = "renamed"\n' >navgan.toml"#, setup.repo.display(), env!("CARGO_BIN_FILE_NAVGAN")))?;
    let run = setup.run(&["run", "--", "cat", "a.txt"])?.exits(0);
    assert!(decoded::<Release>(&fs_err::read(setup.scratch.path("tmp/release"))?)?.released);
    assert_eq!(run.stdout(), "one\n");
    assert!(setup.scratch.settled(), "a helper still runs");
    assert!(!setup.run(&["--json", "release"])?.exits(0).decode::<Release>()?.released);
    let world = setup.boat.world();
    let deleted = world.requests.iter().filter(|request| request.method.as_str() == "DELETE").map(|request| request.url.path()).collect::<Vec<_>>();
    assert_eq!(deleted, [format!("/sandboxes/{ID}")]);
    Ok(())
}

#[test]
fn only_requested_workers_start_and_only_used_spares_survive_until_release() -> Result<(), Failure> {
    let setup = Setup::new("[[ensure]]\nname = 'deps'\nrun = 'cat a.txt >>\"$HOME/prepared\" && grep -qx ready a.txt'\n")?;
    commit(&setup.repo, "prepare the requested snapshot")?;
    write(&setup.repo.join("a.txt"), "ready\n")?;
    let idle_minutes = 7_u64;
    setup.account(&format!("spares = 1\nidle_minutes = {idle_minutes}\nacquire_wait_seconds = 10"))?;
    let run = |args: &[&str], exit| -> Result<(), Failure> {
        setup.run(args)?.exits(exit);
        assert!(setup.scratch.settled(), "a helper for {args:?} still runs");
        Ok(())
    };
    run(&["run", "--", "true"], 0)?;
    let creates = || setup.boat.world().creates().map(Request::body_json::<Creation>).collect::<Result<Vec<_>, _>>();
    let ttl_seconds = idle_minutes * 60;
    let creation = Creation { ttl_seconds, snapshots: false };
    assert_eq!(creates()?, [creation]);
    let committed = ["run", "--commit", "HEAD", "--", "true"];
    let ids = || setup.boat.world().sandboxes.keys().cloned().collect::<Vec<_>>();
    run(&committed, 1)?;
    assert_eq!(ids(), [ID]);
    run(&["run", "--commit", "HEAD"], 0)?;
    assert_eq!(ids(), [ID]);
    let disks = setup.scratch.path("sandbox");
    let synced = disks.join("bx_2");
    assert_eq!((fs_err::read_to_string(synced.join("app/a.txt"))?, fs_err::exists(synced.join("prepared"))?), ("one\n".to_owned(), false));
    commit(&setup.repo, "satisfy the dependency")?;
    run(&committed, 0)?;
    run(&committed, 0)?;
    assert_eq!(creates()?, [creation; 4]);
    let prepared = |id: &str| fs_err::read_to_string(disks.join(id).join("prepared"));
    assert_eq!([prepared(ID)?, prepared("bx_1")?, prepared("bx_3")?], ["ready\n", "one\n", "ready\n"]);
    let ids = ids();
    assert_eq!(ids, [ID, "bx_3"]);

    let file = setup.state_file();
    let supply = |starts_free_at: Option<i64>, offset: usize| -> Result<usize, Failure> {
        let mut state: Value = serde_json::from_slice(&fs_err::read(&file)?)?;
        state["starts_free_at"] = json!(starts_free_at);
        fs_err::write(&file, serde_json::to_vec(&state)?)?;
        let began = Timestamp::now();
        setup.run(&["__helper", "supply", "app-m"])?.exits(0);

        let world = setup.boat.world();
        let window = |at: Timestamp| starts_free_at.map_or(0, |resume| (resume - at.as_millisecond()).unsigned_abs().div_ceil(1000)) + ttl_seconds;
        let expected = window(Timestamp::now())..=window(began);
        let mut changes = world.requests[offset..]
            .iter()
            .filter(|request| matches!(request.method.as_str(), "PATCH" | "DELETE") || creates_sandbox(request))
            .map(|request| {
                let Renewal::TtlSeconds(ttl) = request.body_json()?;
                assert!(expected.contains(&ttl), "{ttl} outside {expected:?}");
                Ok::<_, serde_json::Error>((request.method.as_str(), request.url.path().to_owned()))
            })
            .collect::<Result<Vec<_>, _>>()?;
        changes.sort_unstable();
        let wanted = ids.iter().map(|id| ("PATCH", format!("/sandboxes/{id}"))).collect::<Vec<_>>();
        assert_eq!(changes, wanted, "after starts_free_at = {starts_free_at:?}");
        Ok(world.requests.len())
    };
    let frozen = (Timestamp::now() + SignedDuration::from_hours(1)).as_millisecond();
    let requests = setup.boat.world().requests.len();
    let resumed_at = supply(Some(frozen), requests)?;
    supply(None, resumed_at)?;

    run(&["release"], 0)?;
    assert!(setup.boat.world().sandboxes.is_empty());
    let mut removals = fs_err::read_to_string(setup.scratch.path("engine/state/runs.jsonl"))?
        .lines()
        .filter_map(|line| match decoded(line.as_bytes()) {
            Ok(Activity::Removal { sandbox, commands }) => Some(Ok((sandbox, commands))),
            Ok(Activity::Other) => None,
            Err(error) => Some(Err(error)),
        })
        .collect::<Result<Vec<_>, _>>()?;
    removals.sort_unstable();
    assert_eq!(removals, [("bx_1".to_owned(), 0), ("bx_2".to_owned(), 0), (ID.to_owned(), 1), ("bx_3".to_owned(), 2)]);
    Ok(())
}
