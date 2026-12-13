use core::iter;
use core::num::NonZero;
use core::ops::RangeInclusive;
use core::time::Duration;
use std::io;
use std::process::{ExitStatus, Stdio};

use futures::future::join_all;
use itertools::iproduct;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use strum::{IntoStaticStr, VariantArray};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::process::Command;
use tokio::runtime::{Builder, Runtime};
use tokio::time::sleep;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Lines {
    Short,
    Truncated,
}

impl Lines {
    const fn lengths(self) -> RangeInclusive<usize> {
        match self {
            Self::Short => 16..=160,
            Self::Truncated => 32_768..=262_144,
        }
    }

    fn text(self, bytes: u64) -> Vec<u8> {
        let mut random = ChaCha8Rng::seed_from_u64(SEED);
        iter::repeat_with(|| {
            let (length, returned) = (random.random_range(self.lengths()), random.random_bool(0.5));
            iter::repeat_with(|| random.random_range(b'a'..=b'z')).take(length).chain(returned.then_some(b'\r')).chain(*b"\n").collect::<Vec<_>>()
        })
        .flatten()
        .take(must(usize::try_from(bytes)))
        .collect()
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEXT_BYTES: [u64; 2] = [1 << 20, 128 << 20];
const CHILDREN: [u64; 2] = [1, 8];
const PAYLOAD_BYTES: [u64; 2] = [4 << 10, 1 << 20];
const LIMIT: u64 = 1 << 16;
const SEED: u64 = 0x6C69_6E65_7370_6C69;
const BUFFER: NonZero<usize> = NonZero::new(4096).unwrap();
const GRACE: Duration = Duration::from_secs(2);
const STALL: Duration = Duration::from_secs(30);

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

fn current() -> io::Result<Runtime> { Builder::new_current_thread().build() }

fn reactor() -> io::Result<Runtime> { Builder::new_current_thread().enable_all().build() }

async fn split<T>(text: &T) -> Tally
where T: AsRef<[u8]> {
    let mut tally = Tally::default();
    rasm_process::lines(text.as_ref(), LIMIT, |line| tally = tally.counted(line.as_bytes())).await;
    tally
}

fn expected(text: &[u8]) -> Tally {
    let kept = must(usize::try_from(LIMIT));
    text.split_inclusive(|byte| *byte == b'\n').fold(Tally::default(), |tally, piece| {
        let line = piece.strip_suffix(b"\n").map_or(piece, |line| line.strip_suffix(b"\r").unwrap_or(line));
        tally.counted(line.get(..kept).unwrap_or(line))
    })
}

async fn reaped(payload: &[u8]) -> io::Result<(ExitStatus, Option<io::Result<Vec<u8>>>)> {
    let mut command = Command::new(env!("CARGO_BIN_EXE_echo-peer"));
    command.env_clear().stderr(Stdio::null());
    let (child, mut reader, mut writer) = rasm_process::spawn(command, BUFFER, GRACE).map_err(io::Error::other)?;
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
            sleep(STALL).await;
            GRACE
        },
        reading,
    )
    .await
}

async fn echo<P>(payloads: &P) -> io::Result<Vec<(ExitStatus, Option<io::Result<Vec<u8>>>)>>
where P: AsRef<[Vec<u8>]> {
    join_all(payloads.as_ref().iter().map(Vec::as_slice).map(reaped)).await.into_iter().try_collect()
}

fn echoed(payloads: &[Vec<u8>], outcomes: &io::Result<Vec<(ExitStatus, Option<io::Result<Vec<u8>>>)>>) -> Result<u64, Refused> {
    outcomes.as_ref().or_refuse("children spawn and reap")?.iter().zip(payloads).try_for_each(|((status, read), payload)| {
        let drained = read.as_ref().or_refuse("output drains before the child is reaped")?.as_ref().or_refuse("output reads")?;
        Refused::unless(status.success() && drained == payload, "each child exits successfully and echoes its own payload")
    })?;
    Ok(digest(payloads))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let splits = iproduct!(Lines::VARIANTS, TEXT_BYTES).map(|(&lines, bytes)| {
        Case::awaited(
            current,
            Id::new("line-split", lines.into(), Size::Bytes(bytes)),
            Throughput::Bytes(bytes),
            move |_| lines.text(bytes),
            split,
            |text, tally| {
                Refused::unless(*tally == expected(text), "lines split at each newline, carriage returns stripped, each cut at the limit")
                    .map(|()| digest([tally.lines, tally.bytes].map(usize::to_le_bytes)))
            },
        )
        .concurrent()
    });
    let spawns = iproduct!(CHILDREN, PAYLOAD_BYTES).map(|(children, bytes)| {
        Case::awaited(
            reactor,
            Id::new("spawn-reap", "default", Size::each(children, "children", bytes)),
            Throughput::Bytes(children * bytes),
            move |_| (0..children).map(|child| ChaCha8Rng::seed_from_u64(SEED ^ child).random_iter().take(must(usize::try_from(bytes))).collect()).collect::<Vec<Vec<u8>>>(),
            echo,
            |payloads, outcomes| echoed(payloads, outcomes),
        )
    });
    splits.chain(spawns)
}
