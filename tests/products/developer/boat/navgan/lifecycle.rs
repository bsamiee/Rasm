use jiff::{SignedDuration, Timestamp};
use serde::Deserialize;
use serde_json::{Value, json};
use wiremock::ResponseTemplate;

use crate::support::boat::ID;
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
    let sync = setup.run(&["--json", "run", "--", "true"])?.succeeded().decode::<Sync>()?;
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
    setup.account("machine = \"m\"", "acquire_wait_seconds = 1")?;
    let delay = SignedDuration::from_hours(2);
    let refusal = json!({ "ok": false, "code": "rate_limited", "window": "day", "retryAfterSeconds": delay.as_secs() });
    setup.boat.rule(move |request| (request.method.as_str() == "POST" && request.url.path() == "/sandboxes").then(|| ResponseTemplate::new(429).set_body_json(&refusal)));
    let began = Timestamp::now();
    setup.run(&["--json", "start"])?.fails("start_timeout")?;
    assert!(setup.scratch.settled(), "the initial supply helper still runs");
    let before = serde_json::from_slice::<StartWindow>(&fs_err::read(setup.state_file())?)?.starts_free_at;
    let expected = ((began + delay).as_millisecond())..=((Timestamp::now() + delay).as_millisecond());
    assert!(expected.contains(&before), "deadline {before} outside {expected:?}");

    setup.run(&["--json", "start"])?.fails("start_timeout")?;
    assert!(setup.scratch.settled(), "a second supply helper still runs");
    let after = serde_json::from_slice::<StartWindow>(&fs_err::read(setup.state_file())?)?.starts_free_at;
    let creates = setup.boat.world().requests.iter().filter(|request| request.method.as_str() == "POST" && request.url.path() == "/sandboxes").count();
    assert_eq!((creates, after), (1, before));
    Ok(())
}

#[test]
fn only_requested_workers_start_and_only_used_spares_survive_until_release() -> Result<(), Failure> {
    let setup = Setup::new("[[ensure]]\nname = 'deps'\nrun = 'cat a.txt >>\"$HOME/prepared\" && grep -qx ready a.txt'\n")?;
    commit(&setup.repo, "prepare the requested snapshot")?;
    write(&setup.repo.join("a.txt"), "ready\n")?;
    let idle_minutes = 7_u64;
    setup.account("machine = \"m\"", &format!("spares = 1\nidle_minutes = {idle_minutes}\nacquire_wait_seconds = 10"))?;
    setup.run(&["run", "--", "true"])?.succeeded();
    assert!(setup.scratch.settled(), "the initial supply helper still runs");
    let creates = || {
        setup
            .boat
            .world()
            .requests
            .iter()
            .filter(|request| request.method.as_str() == "POST" && request.url.path() == "/sandboxes")
            .map(wiremock::Request::body_json::<Creation>)
            .collect::<Result<Vec<_>, _>>()
    };
    let ttl_seconds = idle_minutes * 60;
    let creation = Creation { ttl_seconds, snapshots: false };
    assert_eq!(creates()?, [creation]);
    let committed = |guest: &str, exit| -> Result<(), Failure> {
        setup.run_with(&["run", "--commit", "HEAD", "--", "true"], |call| setup.guest(call, guest))?.exits(exit);
        assert!(setup.scratch.settled(), "a helper for {guest} still runs");
        Ok(())
    };
    let ids = || setup.boat.world().sandboxes.keys().cloned().collect::<Vec<_>>();
    committed("failed", 1)?;
    assert_eq!(ids(), [ID]);
    commit(&setup.repo, "satisfy the dependency")?;
    committed("secondary", 0)?;
    committed("secondary", 0)?;
    assert_eq!(creates()?, [creation; 3]);
    assert_eq!(fs_err::read_to_string(setup.scratch.path("home/prepared"))?, "ready\none\nready\n");
    let ids = ids();
    assert_eq!(ids, ["bx_2", ID]);

    let file = setup.state_file();
    let supply = |starts_free_at: Option<i64>, stop_time: Option<u64>, offset: usize| -> Result<usize, Failure> {
        let mut state: Value = serde_json::from_slice(&fs_err::read(&file)?)?;
        state["starts_free_at"] = json!(starts_free_at);
        fs_err::write(&file, serde_json::to_vec(&state)?)?;
        setup.run(&["__helper", "supply", "app-m"])?.succeeded();

        let world = setup.boat.world();
        let mut changes = world.requests[offset..]
            .iter()
            .filter(|request| matches!(request.method.as_str(), "PATCH" | "DELETE") || (request.method.as_str(), request.url.path()) == ("POST", "/sandboxes"))
            .map(|request| {
                let body = match request.body.as_slice() {
                    [] => Value::Null,
                    _ => request.body_json()?,
                };
                Ok::<_, serde_json::Error>((request.method.as_str(), request.url.path().to_owned(), body))
            })
            .collect::<Result<Vec<_>, _>>()?;
        changes.sort_unstable_by(|left, right| left.1.cmp(&right.1));
        let wanted = ids.iter().map(|id| ("PATCH", format!("/sandboxes/{id}"), json!({ "ttlSeconds": stop_time }))).collect::<Vec<_>>();
        assert_eq!(changes, wanted, "after starts_free_at = {starts_free_at:?}");
        Ok(world.requests.len())
    };
    let frozen = (Timestamp::now() + SignedDuration::from_hours(1)).as_millisecond();
    let requests = setup.boat.world().requests.len();
    let resumed_at = supply(Some(frozen), None, requests)?;
    supply(None, Some(ttl_seconds), resumed_at)?;

    setup.run(&["release"])?.succeeded();
    assert!(setup.scratch.settled(), "the release helper still runs");
    assert!(setup.boat.world().sandboxes.is_empty());
    let mut removals = fs_err::read_to_string(setup.scratch.path("engine/state/runs.jsonl"))?
        .lines()
        .filter_map(|line| match serde_json::from_str(line) {
            Ok(Activity::Removal { sandbox, commands }) => Some(Ok((sandbox, commands))),
            Ok(Activity::Other) => None,
            Err(error) => Some(Err(error)),
        })
        .collect::<Result<Vec<_>, _>>()?;
    removals.sort_unstable();
    assert_eq!(removals, [("bx_1".to_owned(), 0), ("bx_2".to_owned(), 2), (ID.to_owned(), 1)]);
    Ok(())
}
