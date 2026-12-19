use std::borrow::Cow;
use std::io::{self, BufRead as _, BufReader, PipeReader, PipeWriter, Write as _};
use std::process::Stdio;

use itertools::iproduct;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, decoded, digest, must};
use serde::{Deserialize, Serialize};
use strum::{IntoStaticStr, VariantArray};

use super::Peer;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Format {
    Csv,
    Json,
}

impl Format {
    fn parsed(self, written: &[u8]) -> Result<Vec<Record>, Refused> {
        match self {
            Self::Csv => csv::ReaderBuilder::new()
                .has_headers(false)
                .from_reader(written)
                .deserialize::<(usize, Cow<'static, str>, usize, Cow<'static, str>)>()
                .map(|row| row.map(|(id, label, height, unit)| Record { id, label, dimension: Dimension { height, unit } }).or_refuse("CSV row decodes"))
                .collect(),
            Self::Json => decoded(&[b"[".as_slice(), written.strip_prefix(b"  },").or_refuse("JSON response opens on the prior record's close")?, b"  }]".as_slice()].concat(), "JSON records decode"),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LABELS: [&str; 4] = ["梁", "سطح", "עמוד", "床,\"slab\""];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(PartialEq, Eq, Serialize, Deserialize)]
struct Dimension {
    height: usize,
    unit: Cow<'static, str>,
}

#[derive(PartialEq, Eq, Serialize, Deserialize)]
struct Record {
    id: usize,
    label: Cow<'static, str>,
    dimension: Dimension,
}

impl Record {
    fn new(id: usize) -> Self { Self { id, label: LABELS[id % LABELS.len()].into(), dimension: Dimension { height: 100 + id % 997, unit: "mm".into() } } }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Session {
    _peer: Peer,
    request: PipeWriter,
    response: PipeReader,
    command: Vec<u8>,
    lines: usize,
    format: Format,
    count: usize,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn exchange(mut request: &PipeWriter, response: &PipeReader, command: &[u8], lines: usize) -> io::Result<Vec<u8>> {
    let mut reader = BufReader::new(response);
    let mut written = Vec::new();
    request.write_all(command)?;
    (0..lines).try_for_each(|_| match reader.read_until(b'\n', &mut written)? {
        0 => Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
        _ => Ok(()),
    })?;
    Ok(written)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Format::VARIANTS, [1_024, 131_072]),
        |(&format, records)| Id::new("console-run", format.into(), Size::new(records, "records")),
        |(&format, records)| {
            let (response, written) = must(io::pipe());
            let (requested, request) = must(io::pipe());
            let peer = Peer::spawn(env!("CARGO_BIN_EXE_console-peer"), |command| {
                _ = command.args(["--format", format.into()]).stdin(requested).stdout(written).stderr(Stdio::null());
            });
            let count = must(usize::try_from(records));
            let lines = match format {
                Format::Csv => 1,
                Format::Json => must(serde_json::to_string_pretty(&Record::new(0))).lines().count(),
            };
            must(exchange(&request, &response, b"1\n", lines + usize::from(matches!(format, Format::Csv))));
            Session { _peer: peer, request, response, command: format!("{count}\n").into_bytes(), lines: lines * count, format, count }
        },
        |peer| exchange(&peer.request, &peer.response, &peer.command, peer.lines),
        |peer, response| {
            let written = response.as_ref().or_refuse("records stream back")?;
            let parsed = peer.format.parsed(written)?;
            Refused::equal(parsed.len(), peer.count, "one parsed record per requested record")?;
            Refused::unless(parsed.into_iter().eq((0..peer.count).map(Record::new)), "parsed output equals the records").map(|()| digest([written]))
        },
    )
    .map(Case::pooled)
}
