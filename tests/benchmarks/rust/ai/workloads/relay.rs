use core::net::Ipv4Addr;
use core::time::Duration;
use std::collections::BTreeSet;
use std::net::TcpListener;
use std::path::Path;
use std::process::Stdio;

use futures::{StreamExt as _, TryStreamExt as _, stream};
use rasm_bench::digest;
use tempfile::TempDir;
use tokio::process::{Child, Command};
use tokio::time;
use url::Url;

use super::http::{Method, call, client, payload};
use super::{Outcome, TRAFFIC_TIMEOUT, decode, ordered_digest, require, settled};

// --- [CONSTANTS] ------------------------------------------------------------------------

pub(crate) const CALLS: usize = 1000;
const IN_FLIGHT: usize = 64;

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn expected(upstreams: usize) -> u64 {
    let sample = payload(1024, None);
    ordered_digest((0..CALLS).map(|id| digest(format!("{}:{id:04}:{sample}", id % upstreams).as_bytes())))
}

pub(crate) async fn run(echo_executable: &str, scratch: &Path, upstreams: usize) -> Outcome<u64> {
    let folder = tempfile::tempdir_in(scratch)?;
    let address = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?.local_addr()?;
    let mut daemon = Command::new(env!("CARGO_BIN_FILE_MCP_MUXER"))
        .args(["--listen", &address.to_string(), "--log-target", "file", "--output-dir"])
        .arg(folder.path())
        .env("HOME", folder.path())
        .current_dir(folder.path())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let origin = format!("http://{address}/");
    let result = time::timeout(TRAFFIC_TIMEOUT, relay(&mut daemon, &folder, &origin, echo_executable, upstreams)).await;
    let stopped = stop(&mut daemon).await;
    settled(result, stopped)
}

async fn relay(daemon: &mut Child, folder: &TempDir, origin: &str, executable: &str, upstreams: usize) -> Outcome<u64> {
    let http = client()?;
    time::timeout(Duration::from_secs(15), async {
        loop {
            require(daemon.try_wait()?.is_none(), || "muxer exited before listening")?;
            if http.get(origin).send().await.is_ok_and(|response| response.status().is_success()) {
                return Ok::<_, Box<dyn core::error::Error + Send + Sync>>(());
            }
            time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await??;
    let urls = (0..upstreams)
        .map(|tag| {
            let mut url = Url::parse(origin)?;
            url.path_segments_mut().map_err(|()| std::io::Error::other("muxer endpoint cannot carry path segments"))?.clear().push(executable).push(&tag.to_string());
            url.query_pairs_mut().append_pair("HOME", &folder.path().display().to_string());
            Ok::<_, Box<dyn core::error::Error + Send + Sync>>(url)
        })
        .collect::<Outcome<Vec<_>>>()?;
    let sample = payload(1024, None);
    let hashes: Vec<u64> = stream::iter(0..CALLS)
        .map(|id| {
            let (http, urls, sample) = (&http, &urls, &sample);
            async move {
                let tag = id % upstreams;
                let text = format!("{id:04}:{sample}");
                call(http, urls[tag].as_str(), Method::Echo, id, &text, &format!("{tag}:{text}")).await
            }
        })
        .buffered(IN_FLIGHT)
        .try_collect()
        .await?;
    let snapshot = decode(&http.get(origin).send().await?.error_for_status()?.bytes().await?)?;
    let servers = snapshot["servers"].as_array().ok_or_else(|| std::io::Error::other("muxer snapshot has no server array"))?;
    let pids = servers.iter().filter_map(|server| server["pid"].as_u64()).collect::<BTreeSet<_>>();
    require(servers.len() == upstreams && pids.len() == upstreams && servers.iter().all(|server| server["starts"] == 1), || "muxer did not serve each distinct upstream exactly once")?;
    Ok(ordered_digest(hashes))
}

async fn stop(daemon: &mut Child) -> Outcome<()> {
    #[cfg(unix)]
    if let Some(id) = daemon.id() {
        nix::sys::signal::kill(nix::unistd::Pid::from_raw(i32::try_from(id)?), nix::sys::signal::Signal::SIGTERM)?;
    }
    #[cfg(not(unix))]
    daemon.start_kill()?;
    let status = match time::timeout(Duration::from_secs(15), daemon.wait()).await {
        Ok(status) => status?,
        Err(elapsed) => {
            daemon.kill().await?;
            return Err(elapsed.into());
        }
    };
    #[cfg(unix)]
    require(status.success(), || format!("muxer exited with {status}"))?;
    #[cfg(not(unix))]
    drop(status);
    Ok(())
}
