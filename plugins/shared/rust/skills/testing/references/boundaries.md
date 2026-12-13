# [BOUNDARIES]

Code meeting an engine, a peer, a clock, or a log takes the crate form of each `code:test` boundary kind below.

## [01]-[REAL_SERVICES]

Behavior that is an engine's answer (a query, a migration, a protocol exchange) runs against that engine:
- `ContainerAsync` removes its container on drop, feature `watchdog` on SIGINT, SIGTERM, or SIGQUIT, and `TESTCONTAINERS_COMMAND=keep` keeps it
- `testcontainers-modules` images default to the module's pinned tag or `latest`, and `ImageExt::with_tag` sets the release production runs
- Code driving an engine itself (a Docker client, a supervisor) starts it through its own driver, as testcontainers would test a second client
- Servers `<crate>` builds take a listener from `TcpListener::bind(("127.0.0.1", 0))` whole, as a port read and bound again races other tests
- Tests join the server, its shutdown completed by the client, and a real client at `local_addr()` under one `timeout`, then compare answers once

Docker hosts resolve from the first source set in row order, and a Docker context sets none:

| [INDEX] | [SOURCE]                                           | [FEATURE]           |
| :-----: | :------------------------------------------------- | :------------------ |
|  [01]   | `tc.host` in `~/.testcontainers.properties`        | `properties-config` |
|  [02]   | `DOCKER_HOST`                                      | None                |
|  [03]   | `docker.host` in `~/.testcontainers.properties`    | `properties-config` |
|  [04]   | Rootful, rootless, and Docker Desktop socket paths | None                |

- Engines on another socket (a VM, Podman, a remote host) take `DOCKER_HOST` from `docker context inspect -f '{{.Endpoints.docker.Host}}'`
- Engines publishing ports at an address their socket does not name take `TESTCONTAINERS_HOST_OVERRIDE=<host>`

Cases against a real service share its daemon with every other run:
- Objects a case creates (a database, a bucket, a container, a unit) take a name from `NEXTEST_TEST_NAME` mapped into the engine's identifier grammar
- Names past the engine's length limit end in a hash of the whole name, as truncation (PostgreSQL at 63 bytes) merges 2 tests into one object
- Cases reading every object on a daemon refuse to start while foreign objects exist, and run alone through `threads-required`

## [02]-[WIRE_DOUBLES]

Wire-level doubles run the whole client stack against scripted answers on a real socket or stream:

```rust
async fn quota(limit: &str) -> MockServer {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(path("/v1/quota")).respond_with(ResponseTemplate::new(200).set_body_json(json!({ "limit": limit }))).mount(&server).await;
    server
}

#[tokio::test]
async fn advertised_quota_in_a_decimal_unit_is_refused_by_its_unit() -> Result<(), url::ParseError> {
    let server = quota("16KB").await;
    let read = advertised(&reqwest::Client::new(), &server.uri().parse()?).await;
    assert_matches!(read, Err(FetchError::Size(SizeError::Unit { found })) if found == "KB", "limit `16KB`");
    Ok(())
}
```

`advertised` reads a quota from `GET /v1/quota` through `error_for_status` and parses its `limit`:
- Requests no mock matches answer 404, which reaches the test as a typed error through the client's `error_for_status`
- Vendor errors the crate classifies come from a mock answering that status (`ResponseTemplate::new(<status>)`), and the crate's mapping runs on it
- `expect(n)` takes a count or a range where the call count is the product (a retry budget, a cache serving a second read)
- Dropping the `MockServer` fails a test whose expectation went unmet, naming each mock by `named`
- `mount_as_scoped` returns a guard verifying its mock on drop, for an expectation one phase of a test holds
- `MockGuard::wait_until_satisfied` returns once the mock's `expect` holds, for calls a spawned task makes
- Answers in turn (a 503, then a 200) mount in call order under `up_to_n_times(<n>)`, as equal-priority mocks match in mount order until spent
- `received_requests` returns each `Request`, and a case whose product is the request sent compares its `body_json::<T>()` record whole
- Closures `Fn(&Request) -> ResponseTemplate` and `Respond` impls answer by rule from each request
- `set_delay` sleeps at wall time on the server's own runtime thread, out of a paused clock's reach
- Client deadline cases pass a deadline parameter and a `set_delay` past it, asserting the typed timeout variant

`tokio_test::io::Builder` scripts a byte peer for a protocol with no server crate:
- Steps run in order, a write differing from its step panics naming the mock, and a read or write step left unrun panics at drop
- Cases ending before their script runs out (a deadline, a refusal) take a `duplex` peer in its place
- `wait` sleeps on tokio's clock, and a paused test moves past it at once
- Peers answering by rule from what they read take a double over `tokio::io::duplex`, as a `Builder` script runs one fixed sequence

## [03]-[FAKES]

Fakes are a second implementor of a capability trait the code under test takes, and generic functions taking its inputs as arguments hold the cases both implementors run:

```rust
struct Fixed(BTreeMap<&'static str, u64>);

impl Quotas for Fixed {
    async fn limit(&self, tenant: &str) -> Result<u64, FetchError> { self.0.get(tenant).copied().ok_or_else(|| FetchError::Tenant { tenant: tenant.to_owned() }) }
}

async fn tenants_quota_is_its_last_accepted_size(quotas: &impl Quotas, tenant: &str, limit: u64) -> Result<(), FetchError> {
    assert_eq!((accepted(quotas, tenant, limit).await?, accepted(quotas, tenant, limit + 1).await?), (true, false), "{tenant} holds {limit} bytes");
    Ok(())
}

#[tokio::test]
async fn fixed_quotas_keep_their_tenants_quota() -> Result<(), FetchError> {
    let (tenant, limit) = ("studio", 16_384);
    tenants_quota_is_its_last_accepted_size(&Fixed(BTreeMap::from([(tenant, limit)])), tenant, limit).await
}
```

`Quotas` is the production trait `accepted` takes, and `Remote`, its HTTP implementor mapping a 404 to `FetchError::Tenant`, runs the same functions over a `MockServer` and once more in the suite against the real service:
- Each shared function holds one claim and each implementor calls it from one test, its state built from the function's arguments
- Cases one implementor alone produces (a 500 kept as `FetchError::Http`) stay rows of that implementor's own tests
- Spies are fakes sending each call as one enum value into an `mpsc` channel the test drains once its source ends, where call order is the product
- Code taking a concrete client, with no trait in its signature, takes a wire double in place of a fake

Doubles rebuild each form on the left to the form beside it:

| [INDEX] | [FOUND]                                                               | [REBUILD]                                              |
| :-----: | :-------------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | `mockall` expectation per call (`expect_<method>().times(<n>)`)       | Fake answering from its state, the case on the outcome |
|  [02]   | Fake returning `anyhow::Error`, `Box<dyn Error>`, or a `String` error | Variant of the crate's own error type                  |

## [04]-[TIME]

Tests of pure code pass literal instants with no clock, and async code over tokio's clock runs paused:

```rust
const DEADLINE: Duration = Duration::from_secs(5);

#[tokio::test(start_paused = true)]
async fn line_one_millisecond_inside_the_deadline_is_read() -> Result<(), LineError> {
    let late = Builder::new().wait(DEADLINE - Duration::from_millis(1)).read(b"16KiB\n").build();
    assert_eq!(line(DEADLINE, 64, late).await?, "16KiB\n", "line sent 1ms inside {DEADLINE:?}");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn silent_peer_is_refused_at_the_deadline() {
    let (silent, _held) = tokio::io::duplex(64);
    let started = Instant::now();
    assert_matches!((line(DEADLINE, 64, silent).await, started.elapsed()), (Err(LineError::Deadline { deadline: DEADLINE }), DEADLINE), "peer silent past {DEADLINE:?}");
}
```

`line` reads one line under a deadline and a byte limit, and `Instant` is `tokio::time::Instant`:
- `start_paused = true` fails to compile under `flavor = "multi_thread"`, and needs tokio's `test-util` feature
- Paused time jumps to the next timer once every task idles, and `timeout` and `sleep` finish at once with `elapsed()` equal to the deadline
- `tokio::time::advance(<step>)` moves the paused clock for checks between deadlines. Await a task's completion before checking the effects of its timer
- Absence holds exactly: a `timeout` on a channel that never answers ends once every task idles, and the test asserts nothing arrived
- Peers under a paused clock are in memory (`duplex`, `Builder`), as answers from a real socket or child process lose to a timer the clock jumps to
- `std::time::Instant` and `SystemTime` keep real time, and a running `spawn_blocking` task holds the paused clock still
- Doubles holding a call open signal entry and await release on `tokio::sync::Notify`, `Semaphore`, or `oneshot`, and tests order tasks with no sleep
- `futures::FutureExt::now_or_never` polls a future once, for a test that a step completes with no wait

## [05]-[EVENTS]

`tracing-test` captures events for code whose product is its log (an audit trail):
- `#[traced_test]` sits below `#[tokio::test]` or above `#[test]`, and `logs_contain` and `logs_assert` read the lines holding the test's span name
- Test packages enable feature `no-env-filter`, as the default filter keeps the test crate's events alone and passes a negative `logs_contain` unseen
- Log assertions run `logs_assert(|lines| ..)`, returning `Err` with the lines on a mismatch, as `assert!(logs_contain(..))` prints `false` alone
- Events on another thread (`std::thread::spawn`, a multi-thread runtime worker) fall outside the test's span
- Work entering the span through `Instrument::in_current_span` stays inside it, as do current-thread `tokio::spawn` tasks
