use core::fmt::{self, Display};
use core::pin::pin;
use core::task::Poll;
use std::borrow::Cow;
use std::io::{self, IsTerminal as _, Write as _};

use anstream::{AutoStream, ColorChoice};
use anstyle::Style;
use clap::builder::Styles;
use clap::{Args, ValueEnum};
use comfy_table::{Cell, CellAlignment, ContentArrangement, Table, presets};
use futures::future::{BoxFuture, Shared};
use futures::{FutureExt as _, Stream, StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use minus::Pager;
use minus::hooks::Hook;
use nonempty_collections::NEVec;
use rasm_processes::signals::Signal;
use serde_core::Serialize;
use serde_json::Serializer;
use serde_json::ser::{Formatter as _, PrettyFormatter};
use tracing_indicatif::{IndicatifWriter, suspend_tracing_indicatif, writer};
use tracing_subscriber::fmt::writer::EitherWriter;

use super::cells::{self, Columns};
use super::{OutputError, theme};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OPTIONS]

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
pub enum Format {
    #[value(help = "Text for a person, rows as a table sized to the terminal")]
    Text,
    #[value(help = "Comma-separated records with a header")]
    Csv,
    #[value(help = "One JSON document, rows as an array")]
    Json,
    #[value(help = "One JSON value per line")]
    Jsonl,
}

#[derive(Clone, Copy, Debug, Default, ValueEnum)]
pub enum Paging {
    #[default]
    #[value(help = "Page text taller than the terminal")]
    Auto,
    #[value(help = "Page all text")]
    Always,
    #[value(help = "Write text without paging")]
    Never,
}

#[derive(Args, Clone, Copy, Debug, Default)]
#[group(skip)]
#[command(next_help_heading = "Output")]
pub struct Options {
    #[arg(long, global = true, value_enum, help = "Output format, text on a terminal and JSON lines elsewhere")]
    pub format: Option<Format>,
    #[arg(long, global = true, value_name = "WHEN", value_enum, default_value_t, help = "Page text on a terminal through the in-process pager")]
    pub paging: Paging,
}

impl Options {
    #[must_use]
    pub fn open(self, styles: &Styles, stop: impl Future<Output = Option<Signal>> + Send + 'static) -> Output {
        let terminal = io::stdout().is_terminal();
        let format = match self.format {
            Some(format) => format,
            None if terminal => Format::Text,
            None => Format::Jsonl,
        };
        let header = match AutoStream::choice(&io::stdout()) {
            ColorChoice::Never => Style::new(),
            ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => *styles.get_header(),
        };
        Output { format, paging: self.paging, header, stop: stop.boxed().shared(), terminal }
    }
}

#[derive(Clone, Debug)]
pub struct Output {
    pub format: Format,
    pub paging: Paging,
    pub header: Style,
    pub stop: Shared<BoxFuture<'static, Option<Signal>>>,
    terminal: bool,
}

impl Output {
    pub fn document(&self, document: &(impl Serialize + Display)) -> Result<(), OutputError> {
        let mut output = destination(self.terminal);
        delivered(match self.format {
            Format::Text => shown(document, self.paging, self.terminal),
            Format::Json => {
                let encoded = serde_json::to_vec_pretty(document).map_err(|source| OutputError::Document(source.into()))?;
                [encoded.as_slice(), b"\n"].into_iter().try_for_each(|part| output.write_all(part)).and_then(|()| output.flush()).map_err(OutputError::from)
            }
            format @ (Format::Csv | Format::Jsonl) => {
                let mut sink = Sink::new(format, output);
                sink.record(0, document).and_then(|()| sink.flush().map_err(OutputError::from)).map_err(|error| match error {
                    OutputError::Encode { source, .. } => OutputError::Document(source),
                    other => other,
                })
            }
        })
    }

    pub async fn rows<R, E>(&self, items: impl Stream<Item = Result<R, E>>) -> Result<(), NEVec<E>>
    where
        R: Serialize,
        E: From<OutputError>,
    {
        let mut sink = Sink::new(self.format, destination(self.terminal));
        let mut items = pin!(items.take_until(self.stop.clone()));
        let mut numbered = items.as_mut().enumerate();
        let mut failures = Vec::new();
        let flow = match sink.start() {
            Ok(()) =>
                stream::poll_fn(|context| match numbered.poll_next_unpin(context) {
                    Poll::Ready(Some((row, item))) => Poll::Ready(Some(sink.accept(row, item, &mut failures))),
                    Poll::Ready(None) => Poll::Ready(None),
                    Poll::Pending => {
                        sink.flush().map_err(OutputError::from)?;
                        Poll::Pending
                    }
                })
                .try_collect::<()>()
                .await,
            Err(source) => Err(OutputError::from(source)),
        };
        let paged = self.terminal && !items.is_stopped();
        failures.extend(delivered(flow.and_then(|()| sink.finish(self.paging, paged, &self.header))).err().map(E::from));
        NEVec::try_from_vec(failures).map_or(Ok(()), Err)
    }
}

// --- [SINKS]

enum Header {
    Pending,
    Written,
}

enum Sink<W: io::Write> {
    Json { output: W, array: Option<(PrettyFormatter<'static>, bool)>, scratch: Vec<u8> },
    Csv { writer: Box<csv::Writer<W>>, columns: Columns, header: Header },
    Grid { table: Box<Table>, columns: Columns },
}

impl<W: io::Write> Sink<W> {
    fn new(format: Format, output: W) -> Self {
        match format {
            Format::Text => {
                let mut table = Box::new(Table::new());
                table.load_style(presets::UTF8_FULL_CONDENSED).set_content_arrangement(ContentArrangement::Dynamic).enforce_styling();
                Self::Grid { table, columns: Columns::default() }
            }
            Format::Csv => Self::Csv { writer: Box::new(csv::WriterBuilder::new().has_headers(false).from_writer(output)), columns: Columns::default(), header: Header::Pending },
            Format::Json => Self::Json { output, array: Some((PrettyFormatter::new(), true)), scratch: Vec::new() },
            Format::Jsonl => Self::Json { output, array: None, scratch: Vec::new() },
        }
    }

    fn start(&mut self) -> io::Result<()> {
        match self {
            Self::Json { output, array: Some((formatter, _)), .. } => formatter.begin_array(output),
            Self::Json { array: None, .. } | Self::Csv { .. } | Self::Grid { .. } => Ok(()),
        }
    }

    fn accept<R, E>(&mut self, row: usize, item: Result<R, E>, failures: &mut Vec<E>) -> Result<(), OutputError>
    where
        R: Serialize,
        E: From<OutputError>,
    {
        let recorded = match item {
            Ok(value) => self.record(row, &value),
            Err(error) => {
                failures.push(error);
                Ok(())
            }
        };
        match recorded {
            Err(error @ OutputError::Write { .. }) => Err(error),
            Err(error @ (OutputError::Encode { .. } | OutputError::Column { .. } | OutputError::Document(_) | OutputError::Pager(_) | OutputError::Prompt(_) | OutputError::Worker(_))) => {
                failures.push(E::from(error));
                Ok(())
            }
            Ok(()) => Ok(()),
        }
    }

    fn record(&mut self, row: usize, value: &impl Serialize) -> Result<(), OutputError> {
        let encode = |source: serde_json::Error| OutputError::Encode { row, source: source.into() };
        match self {
            Self::Json { output, array, scratch } => {
                scratch.clear();
                match array {
                    Some((formatter, first)) => {
                        formatter.begin_array_value(scratch, *first)?;
                        value.serialize(&mut Serializer::with_formatter(&mut *scratch, formatter.clone())).map_err(encode)?;
                        formatter.end_array_value(scratch)?;
                        *first = false;
                    }
                    None => {
                        serde_json::to_writer(&mut *scratch, value).map_err(encode)?;
                        scratch.push(b'\n');
                    }
                }
                output.write_all(scratch).map_err(OutputError::from)
            }
            Self::Csv { writer, columns, header } => {
                columns.fill(value, row, matches!(header, Header::Written))?;
                match core::mem::replace(header, Header::Written) {
                    Header::Pending => columns.labels().map(|labels| writer.write_record(labels)).transpose().map_err(io::Error::from)?,
                    Header::Written => None,
                };
                writer.serialize(&*columns).map_err(io::Error::from).map_err(OutputError::from)
            }
            Self::Grid { table, columns } => {
                columns.fill(value, row, false)?;
                table.add_row(columns.fields.drain(..).map(|field| field.map_or_else(|| Cell::new("").set_alignment(CellAlignment::Left), Cell::from)));
                Ok(())
            }
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Csv { writer, .. } => writer.flush(),
            Self::Json { output, .. } => output.flush(),
            Self::Grid { .. } => Ok(()),
        }
    }

    fn finish(self, paging: Paging, available: bool, header: &Style) -> Result<(), OutputError> {
        match self {
            mut sink @ (Self::Json { array: None, .. } | Self::Csv { .. }) => sink.flush().map_err(OutputError::from),
            Self::Json { mut output, array: Some((mut formatter, _)), .. } => formatter.end_array(&mut output).and_then(|()| writeln!(output)).and_then(|()| output.flush()).map_err(OutputError::from),
            Self::Grid { table, .. } if table.is_empty() => Ok(()),
            Self::Grid { mut table, columns } => {
                columns.labels().into_iter().for_each(|labels| {
                    table.set_header(labels.map(|name| theme::styled(Cell::new_owned(cells::escaped(Cow::Borrowed(name)).into_owned()), header)));
                });
                shown(&fmt::from_fn(|formatter| write!(formatter, "{}", table.lines().format("\n"))), paging, available)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn destination(terminal: bool) -> EitherWriter<IndicatifWriter<writer::Stdout>, io::Stdout> {
    terminal.then(writer::get_indicatif_stdout_writer).flatten().map_or_else(|| EitherWriter::B(io::stdout()), EitherWriter::A)
}

fn delivered(written: Result<(), OutputError>) -> Result<(), OutputError> {
    match written {
        Err(OutputError::Write { source }) if source.kind() == io::ErrorKind::BrokenPipe => Ok(()),
        outcome => outcome,
    }
}

fn shown(text: &impl Display, paging: Paging, available: bool) -> Result<(), OutputError> {
    suspend_tracing_indicatif(|| match paging {
        Paging::Auto | Paging::Always if available => {
            let pager = Pager::new();
            pager.remove_hook(Hook::PostPagerExit, 1)?;
            pager.set_run_no_overflow(matches!(paging, Paging::Always))?;
            pager.set_text(text.to_string())?;
            minus::page_all(pager).map_err(OutputError::from)
        }
        Paging::Auto | Paging::Always | Paging::Never => writeln!(anstream::stdout().lock(), "{text}").map_err(OutputError::from),
    })
}
