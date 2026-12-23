use core::fmt;
use std::io::{self, Read as _};
use std::process::Stdio;

use csv::StringRecord;
use futures::{TryStreamExt as _, stream};
use itertools::iproduct;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_bench_terminal::records::Record;
use serde::Deserializer as _;
use serde::de::{Error as _, IgnoredAny, SeqAccess, Visitor};
use strum::{IntoStaticStr, VariantArray};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::{ChildStdin, ChildStdout};
use tokio::time::timeout;

use super::{Peer, RESPONSE_LIMIT};

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn exchange(request: &mut ChildStdin, response: &mut BufReader<ChildStdout>, command: &[u8], lines: usize) -> io::Result<Vec<u8>> {
    let mut written = Vec::new();
    let receiving = stream::try_unfold((lines, response, &mut written), async |(remaining, reader, buffer)| match remaining {
        0 => Ok(None),
        _ => match reader.read_until(b'\n', buffer).await? {
            0 => Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
            _ => Ok(Some(((), (remaining - 1, reader, buffer)))),
        },
    })
    .try_collect::<()>();
    timeout(RESPONSE_LIMIT, async {
        request.write_all(command).await?;
        receiving.await
    })
    .await??;
    Ok(written)
}

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Format {
    Csv,
    Json,
}

impl Format {
    fn record_lines(self) -> serde_json::Result<usize> {
        match self {
            Self::Csv => Ok(1),
            Self::Json => serde_json::to_string_pretty(&Record::new(0)).map(|wire| wire.lines().count()),
        }
    }

    fn decoded(self, written: &[u8], count: usize) -> Result<(), Refused> {
        match self {
            Self::Csv => {
                let mut rows = csv::ReaderBuilder::new().has_headers(false).from_reader(written);
                let mut row = StringRecord::new();
                (0..count).try_for_each(|id| {
                    Refused::unless(rows.read_record(&mut row).or_refuse("CSV row reads")?, "one parsed record per requested record")?;
                    let record: Record<&str> = row.deserialize(None).or_refuse("CSV row decodes")?;
                    Refused::unless(record.agrees(id), "parsed output equals the records")
                })?;
                Refused::unless(!rows.read_record(&mut row).or_refuse("CSV row reads")?, "one parsed record per requested record")
            }
            Self::Json => {
                let records = written.strip_prefix(b"  },").or_refuse("JSON response opens on the prior record's close")?;
                let source = b"[".as_slice().chain(records).chain(b"  }]".as_slice());
                let mut json = serde_json::Deserializer::from_reader(source);
                json.deserialize_seq(Records(count)).and_then(|()| json.end()).or_refuse("JSON records decode and equal the requested records")
            }
        }
    }
}

struct Records(usize);

impl<'de> Visitor<'de> for Records {
    type Value = ();

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result { write!(formatter, "{} requested records in order", self.0) }

    fn visit_seq<A>(self, mut seq: A) -> Result<(), A::Error>
    where A: SeqAccess<'de> {
        (0..self.0).try_for_each(|id| match seq.next_element::<Record<String>>()? {
            Some(record) if record.agrees(id) => Ok(()),
            Some(record) => Err(A::Error::custom(format_args!("unexpected record {record:?} at index {id}"))),
            None => Err(A::Error::invalid_length(id, &self)),
        })?;
        match seq.next_element::<IgnoredAny>()? {
            None => Ok(()),
            Some(_) => Err(A::Error::invalid_length(self.0 + 1, &self)),
        }
    }
}

struct Session {
    request: ChildStdin,
    response: BufReader<ChildStdout>,
    count: usize,
    command: String,
    lines: usize,
    format: Format,
    peer: Peer,
}

impl Session {
    fn open(format: Format, count: usize) -> io::Result<Self> {
        let mut peer = Peer::spawn(env!("CARGO_BIN_EXE_console-peer"), |command| {
            _ = command.args(["--format", format.into()]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
        })?;
        let (mut request, response) = peer.child.stdin.take().zip(peer.child.stdout.take()).ok_or(io::ErrorKind::BrokenPipe)?;
        let mut response = BufReader::new(response);
        let lines = format.record_lines().map_err(io::Error::other)?;
        let priming = lines + usize::from(matches!(format, Format::Csv));
        peer.runtime.block_on(exchange(&mut request, &mut response, b"1\n", priming))?;
        Ok(Self { request, response, count, command: format!("{count}\n"), lines: lines * count, format, peer })
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::stateful(
        iproduct!(Format::VARIANTS, [1_024, 131_072]),
        |(&format, records)| Id::new("console-run", format.into(), Size::new(records, "records")),
        |(&format, records)| must(Session::open(format, must(usize::try_from(records)))),
        |session| session.peer.runtime.block_on(exchange(&mut session.request, &mut session.response, session.command.as_bytes(), session.lines)),
        |session, response| {
            let written = response.as_ref().or_refuse("records stream back")?;
            session.format.decoded(written, session.count).map(|()| digest([written]))
        },
    )
    .map(Case::pooled)
}
