use core::future::pending;
use core::time::Duration;
use std::process::Stdio;

use criterion::Throughput;
use futures::future::join_all;
use rasm_bench::SeededRng;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::process::Command;
use tokio::runtime::{Builder, Runtime};
use tokio::time::timeout;

use super::{AllocationGate, Case, Id, Outcome, Suite, fingerprint, invariant};

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRACE: Duration = Duration::from_secs(2);
const BOUND: Duration = Duration::from_secs(12);
const BUFFER: usize = 4096;

// --- [MODELS] --------------------------------------------------------------------------

struct Streams {
    runtime: Runtime,
    peer: &'static str,
    payloads: Vec<Vec<u8>>,
}

impl Streams {
    fn new(peer: &'static str, bytes: u32, children: u32) -> Outcome<(Self, u64)> {
        let bytes = usize::try_from(bytes)?;
        let payloads = (0..children).map(|child| SeededRng::new(559 + u64::from(child)).flat_map(u64::to_le_bytes).take(bytes).collect::<Vec<_>>()).collect::<Vec<_>>();
        let expected = fingerprint(&payloads);
        Ok((Self { runtime: Builder::new_current_thread().enable_all().build()?, peer, payloads }, expected))
    }

    async fn echo(&self, payload: &[u8]) -> Outcome<Vec<u8>> {
        let mut command = Command::new(self.peer);
        command.env_clear().stderr(Stdio::null());
        let (child, mut reader, mut writer) = rasm_process::spawn(command, BUFFER, GRACE)?;
        let (status, received) = timeout(
            BOUND,
            rasm_process::reap(child, GRACE, pending(), async {
                let sending = async move {
                    writer.write_all(payload).await?;
                    writer.shutdown().await
                };
                let mut output = Vec::with_capacity(payload.len());
                let (sent, read) = tokio::join!(sending, reader.read_to_end(&mut output));
                sent?;
                read?;
                Ok::<_, std::io::Error>(output)
            }),
        )
        .await??;
        match (status.success(), received) {
            (true, Some(output)) => Ok(output?),
            (true, None) => Err(invariant("echo stream was not drained before reap").into()),
            (false, _) => Err(invariant("echo process did not exit successfully").into()),
        }
    }

    fn exchange(&self) -> Outcome<Vec<Vec<u8>>> { self.runtime.block_on(join_all(self.payloads.iter().map(|payload| self.echo(payload)))).into_iter().collect() }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases(peer: &'static str) -> Vec<Case> {
    [("easy-1x4kib", 1, 4_096), ("easy-8x4kib", 8, 4_096), ("hard-1x256kib", 1, 262_144), ("hard-8x256kib", 8, 262_144)]
        .into_iter()
        .map(|(scale, children, bytes)| {
            Case::new(
                Id { suite: Suite::Process, name: "spawn-reap-echo", scale, throughput: Throughput::Bytes(u64::from(children) * u64::from(bytes)), allocation: AllocationGate::Balanced },
                move || Streams::new(peer, bytes, children),
                Streams::exchange,
                |output| Ok(fingerprint(output)),
            )
        })
        .collect()
}
