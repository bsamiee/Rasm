use core::cell::Cell;
use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::time::Duration;
use std::io;
use std::path::Path;
use std::process::{ExitStatus, Stdio};

use futures::future::join_all;
use itertools::iproduct;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest};
use strum::{IntoStaticStr, VariantArray};
use tempfile::TempDir;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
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
const GRACE: Duration = Duration::from_secs(2);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy, Default, PartialEq, Eq)]
struct Tally {
    lines: usize,
    bytes: usize,
}

impl Tally {
    const fn counted(self, line: &[u8]) -> Self { Self { lines: self.lines + 1, bytes: self.bytes + line.len() } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn echoed(folder: &Path, payload: &[u8]) -> io::Result<(ExitStatus, Option<io::Result<Vec<u8>>>)> {
    let mut command = rasm_testing::process::isolated(env!("CARGO_BIN_EXE_echo-peer"), folder)?;
    command.stderr(Stdio::null());
    let (child, mut reader, mut writer) = rasm_cli::process::Group::connected(command, const { NonZero::new(4096).unwrap() }, GRACE).map_err(io::Error::other)?;
    let sending = async move {
        writer.write_all(payload).await?;
        writer.shutdown().await
    };
    let reading = async move {
        let mut output = Vec::with_capacity(payload.len());
        let (sent, read) = tokio::join!(sending, reader.read_to_end(&mut output));
        sent.and(read).map(|_| output)
    };
    child
        .reap(
            GRACE,
            async {
                sleep(Duration::from_secs(30)).await;
                GRACE
            },
            reading,
        )
        .await
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::awaited(
        || Builder::new_current_thread().build(),
        iproduct!(Lines::VARIANTS, [1 << 20, 128 << 20]),
        |(&lines, bytes)| Id::new("line-split", lines.into(), Size::Bytes(bytes)),
        async |(&lines, bytes)| {
            let lengths = match lines {
                Lines::Short => 16_usize..=160,
                Lines::Truncated => 32_768..=262_144,
            };
            let mut random = ChaCha8Rng::seed_from_u64(SEED);
            let capacity = usize::try_from(bytes).or_refuse("text length fits in memory")?;
            let mut text = Vec::with_capacity(capacity);
            _ = iter::repeat(()).try_for_each(|()| {
                (text.len() < capacity).then_some(()).map_or(ControlFlow::Break(()), ControlFlow::Continue)?;
                let (length, returned) = (random.random_range(lengths.clone()), random.random_bool(0.5));
                let end = text.len() + length;
                text.resize_with(end.min(capacity), || random.random_range(b'a'..=b'z'));
                text.extend(iter::chain(returned.then_some(b'\r'), *b"\n").take(capacity.saturating_sub(end)));
                ControlFlow::Continue(())
            });
            let kept = usize::try_from(LIMIT).or_refuse("line limit fits in memory")?;
            let expected = text.split_inclusive(|&byte| byte == b'\n').fold(Tally::default(), |summary, piece| {
                let line = piece.strip_suffix(b"\r\n").or_else(|| piece.strip_suffix(b"\n")).unwrap_or(piece);
                summary.counted(line.get(..kept).unwrap_or(line))
            });
            Ok((text, expected))
        },
        async |(text, _): &(Vec<u8>, Tally)| {
            let tally = Cell::new(Tally::default());
            rasm_cli::process::lines(text.as_slice(), LIMIT, |line| tally.update(|count| count.counted(line.as_bytes()))).await;
            tally.into_inner()
        },
        |(_, expected), tally| {
            Refused::unless(tally == expected, "lines split at each newline, carriage returns stripped, each cut at the limit").map(|()| digest([tally.lines, tally.bytes].map(usize::to_le_bytes)))
        },
    )
    .chain(Case::awaited(
        || Builder::new_current_thread().enable_all().build(),
        iproduct!([1, 8], [4 << 10, 1 << 20]),
        |(children, bytes)| Id::new("spawn-reap", "default", Size::each(children, "children", bytes)),
        async |(children, bytes)| {
            let length = usize::try_from(bytes).or_refuse("payload length fits in memory")?;
            (0..children)
                .map(|child| {
                    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR")).or_refuse("create echo fixture directory")?;
                    let mut payload = Vec::with_capacity(length);
                    payload.extend(ChaCha8Rng::seed_from_u64(SEED ^ child).random_iter::<u8>().take(length));
                    Ok((folder, payload))
                })
                .collect::<Result<Vec<_>, _>>()
        },
        async |fixtures: &Vec<(TempDir, Vec<u8>)>| join_all(fixtures.iter().map(|(folder, payload)| echoed(folder.path(), payload))).await,
        |fixtures, outcomes| {
            let refusals = iter::zip(outcomes, fixtures)
                .map(|(outcome, (_, payload))| {
                    let (status, read) = outcome.as_ref().or_refuse("child spawns and is reaped")?;
                    let drained = read.as_ref().or_refuse("output drains before the child is reaped")?.as_ref().or_refuse("output reads")?;
                    Refused::unless(status.success() && drained == payload, "each child exits successfully and echoes its own payload")
                })
                .filter_map(Result::err)
                .collect::<Vec<_>>();
            refusals.is_empty().then(|| digest(fixtures.iter().map(|(_, payload)| payload))).ok_or_else(|| Refused::joined("child outcomes", refusals))
        },
    ))
}
