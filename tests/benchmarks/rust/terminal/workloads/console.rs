use core::iter;
use std::io::{self, BufRead as _, BufReader, PipeReader, PipeWriter, Write as _};
use std::process::{Child, Command, Stdio};

use itertools::iproduct;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use serde::{Deserialize, Serialize};
use strum::{IntoStaticStr, VariantArray};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Format {
    Csv,
    Json,
}

impl Format {
    fn lines(self) -> usize {
        match self {
            Self::Csv => 1,
            Self::Json => must(serde_json::to_string_pretty(&Record::new(0))).matches('\n').count() + 1,
        }
    }

    const fn header(self) -> usize {
        match self {
            Self::Csv => 1,
            Self::Json => 0,
        }
    }

    fn parsed(self, written: &[u8]) -> Result<Vec<Record>, Refused> {
        match self {
            Self::Csv => csv::ReaderBuilder::new()
                .has_headers(false)
                .from_reader(written)
                .deserialize::<(usize, String, usize, String)>()
                .map(|row| row.map(|(id, label, height, unit)| Record { id, label, dimension: Dimension { height, unit } }).or_refuse("CSV row decodes"))
                .collect(),
            Self::Json => serde_json::from_slice(&[b"[".as_slice(), written.strip_prefix(b"  },").or_refuse("JSON response opens on the prior record's close")?, b"  }]".as_slice()].concat())
                .or_refuse("JSON records decode"),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RECORDS: [u64; 2] = [1_024, 131_072];
const LABELS: [&str; 4] = ["梁", "سطح", "עמוד", "床,\"slab\""];
const FOLDER: &str = env!("CARGO_TARGET_TMPDIR");

// --- [MODELS] --------------------------------------------------------------------------

#[derive(PartialEq, Eq, Serialize, Deserialize)]
struct Dimension {
    height: usize,
    unit: String,
}

#[derive(PartialEq, Eq, Serialize, Deserialize)]
struct Record {
    id: usize,
    label: String,
    dimension: Dimension,
}

impl Record {
    fn new(id: usize) -> Self { Self { id, label: LABELS[id % LABELS.len()].to_owned(), dimension: Dimension { height: 100 + id % 997, unit: "mm".to_owned() } } }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Peer {
    child: Child,
    request: PipeWriter,
    response: PipeReader,
    command: Vec<u8>,
    lines: usize,
    format: Format,
    expected: Vec<Record>,
}

impl Peer {
    fn new(format: Format, records: u64) -> Self {
        let (response, written) = must(io::pipe());
        let (requested, request) = must(io::pipe());
        let child = must(
            Command::new(env!("CARGO_BIN_EXE_console-peer"))
                .args(["--log-target", "stderr", "--log-level", "off", "--sdk-disabled", "true", "--color", "never", "--format", format.into()])
                .env_clear()
                .envs([("HOME", FOLDER), ("TMPDIR", FOLDER)])
                .current_dir(FOLDER)
                .stdin(requested)
                .stdout(written)
                .stderr(Stdio::null())
                .spawn(),
        );
        let count = must(usize::try_from(records));
        must(exchange(&request, &response, b"1\n", format.lines() + format.header()));
        Self { child, request, response, command: format!("{count}\n").into_bytes(), lines: format.lines() * count, format, expected: (0..count).map(Record::new).collect() }
    }
}

impl Drop for Peer {
    fn drop(&mut self) { drop(self.child.kill().and_then(|()| self.child.wait())); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn exchange(mut request: &PipeWriter, response: &PipeReader, command: &[u8], lines: usize) -> io::Result<Vec<u8>> {
    let mut reader = BufReader::new(response);
    request.write_all(command)?;
    iter::repeat_n((), lines).try_fold(Vec::new(), |mut written, ()| {
        reader.read_until(b'\n', &mut written).and_then(|read| match read {
            0 => Err(io::ErrorKind::UnexpectedEof.into()),
            _ => Ok(written),
        })
    })
}

fn serve(peer: &Peer) -> io::Result<Vec<u8>> { exchange(&peer.request, &peer.response, &peer.command, peer.lines) }

fn served(peer: &Peer, response: &io::Result<Vec<u8>>) -> Result<u64, Refused> {
    let written = response.as_ref().or_refuse("records stream back")?;
    let records = peer.format.parsed(written)?;
    Refused::equal(records.len(), peer.expected.len(), "one parsed record per requested record")?;
    Refused::unless(records == peer.expected, "parsed output equals the records").map(|()| digest([written]))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Format::VARIANTS, RECORDS).map(|(&format, records)| {
        Case::new(Id::new("console-run", format.into(), Size::new(records, "records")), Throughput::Elements(records), move || Peer::new(format, records), serve, served).pooled()
    })
}
