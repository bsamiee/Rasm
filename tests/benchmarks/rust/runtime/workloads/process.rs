use core::cell::Cell;
use core::iter;
use core::num::NonZero;
use core::time::Duration;
use std::io;
use std::process::Stdio;

use criterion::Throughput;
use futures::future::join_all;
use itertools::iproduct;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use strum::{IntoStaticStr, VariantArray};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::process::Command;
use tokio::runtime::Builder;
use tokio::time::sleep;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Lines {
    Short,
    Truncated,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMIT: u64 = 1 << 16;
const SEED: u64 = 0x6C69_6E65_7370_6C69;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy, Default, PartialEq, Eq)]
struct Tally {
    lines: usize,
    bytes: usize,
}

impl Tally {
    const fn counted(self, line: &[u8]) -> Self { Self { lines: self.lines + 1, bytes: self.bytes + line.len() } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let splits = iproduct!(Lines::VARIANTS, [1 << 20, 128 << 20]).map(|(&lines, bytes)| {
        Case::awaited(
            || Builder::new_current_thread().build(),
            Id::new("line-split", lines.into(), Size::Bytes(bytes)),
            Throughput::Bytes(bytes),
            move |_| {
                let lengths = match lines {
                    Lines::Short => 16..=160,
                    Lines::Truncated => 32_768..=262_144,
                };
                let mut random = ChaCha8Rng::seed_from_u64(SEED);
                iter::repeat_with(|| {
                    let (length, returned) = (random.random_range(lengths.clone()), random.random_bool(0.5));
                    iter::repeat_with(|| random.random_range(b'a'..=b'z')).take(length).chain(returned.then_some(b'\r')).chain(*b"\n").collect::<Vec<_>>()
                })
                .flatten()
                .take(must(usize::try_from(bytes)))
                .collect::<Vec<_>>()
            },
            async |text| {
                let tally = Cell::new(Tally::default());
                rasm_process::lines(text.as_slice(), LIMIT, |line| tally.update(|held| held.counted(line.as_bytes()))).await;
                tally.into_inner()
            },
            |text, tally| {
                let kept = must(usize::try_from(LIMIT));
                let expected = text.split_inclusive(|&byte| byte == b'\n').fold(Tally::default(), |summary, piece| {
                    let line = piece.strip_suffix(b"\n").map_or(piece, |line| line.strip_suffix(b"\r").unwrap_or(line));
                    summary.counted(line.get(..kept).unwrap_or(line))
                });
                Refused::unless(*tally == expected, "lines split at each newline, carriage returns stripped, each cut at the limit")
                    .map(|()| digest([tally.lines, tally.bytes].map(usize::to_le_bytes)))
            },
        )
        .concurrent()
    });
    let spawns = iproduct!([1, 8], [4 << 10, 1 << 20]).map(|(children, bytes)| {
        Case::awaited(
            || Builder::new_current_thread().enable_all().build(),
            Id::new("spawn-reap", "default", Size::each(children, "children", bytes)),
            Throughput::Bytes(children * bytes),
            move |_| (0..children).map(|child| ChaCha8Rng::seed_from_u64(SEED ^ child).random_iter().take(must(usize::try_from(bytes))).collect()).collect::<Vec<Vec<u8>>>(),
            async |payloads| {
                const GRACE: Duration = Duration::from_secs(2);

                join_all(payloads.iter().map(Vec::as_slice).map(async |payload| {
                    let mut command = Command::new(env!("CARGO_BIN_EXE_echo-peer"));
                    command.env_clear().stderr(Stdio::null());
                    let (child, mut reader, mut writer) = rasm_process::spawn(command, const { NonZero::new(4096).unwrap() }, GRACE).map_err(io::Error::other)?;
                    let sending = async move {
                        writer.write_all(payload).await?;
                        writer.shutdown().await
                    };
                    let reading = async move {
                        let mut output = Vec::with_capacity(payload.len());
                        let (sent, read) = tokio::join!(sending, reader.read_to_end(&mut output));
                        sent.and(read).map(|_| output)
                    };
                    rasm_process::reap(
                        child,
                        GRACE,
                        async {
                            sleep(Duration::from_secs(30)).await;
                            GRACE
                        },
                        reading,
                    )
                    .await
                }))
                .await
            },
            |payloads, outcomes| {
                let refusals = iter::zip(outcomes, payloads)
                    .map(|(outcome, payload)| {
                        let (status, read) = outcome.as_ref().or_refuse("child spawns and is reaped")?;
                        let drained = read.as_ref().or_refuse("output drains before the child is reaped")?.as_ref().or_refuse("output reads")?;
                        Refused::unless(status.success() && drained == payload, "each child exits successfully and echoes its own payload")
                    })
                    .filter_map(Result::err)
                    .collect::<Vec<_>>();
                refusals.is_empty().then(|| digest(payloads)).ok_or_else(|| Refused::joined("child outcomes", refusals))
            },
        )
    });
    splits.chain(spawns)
}
