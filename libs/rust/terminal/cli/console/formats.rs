use core::task::Poll;
use std::borrow::Cow;
use std::io::{self, IsTerminal as _, Write as _};

use anstream::{AutoStream, ColorChoice};
use anstyle::Style;
use clap::{Args, ValueEnum};
use comfy_table::{Cell, CellAlignment, ContentArrangement, Table, presets};
use futures::stream::TakeUntil;
use futures::{Stream, StreamExt as _, TryStreamExt as _, executor, stream};
use itertools::Itertools as _;
use minus::Pager;
use minus::hooks::Hook;
use nonempty_collections::NEVec;
use serde::Serialize;
use serde_json::Serializer;
use serde_json::ser::{Formatter as _, PrettyFormatter};
use sysexits::ExitCode;
use tracing_indicatif::{IndicatifWriter, suspend_tracing_indicatif, writer};
use tracing_subscriber::fmt::writer::EitherWriter;

use super::cells::{self, Columns};
use super::{OutputError, theme};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, ValueEnum)]
enum Format {
    #[value(help = "Table sized to the terminal, paged when taller")]
    Grid,
    #[value(help = "Comma-separated records with a header")]
    Csv,
    #[value(help = "One JSON array")]
    Json,
    #[value(help = "One JSON value per line")]
    Jsonl,
}

#[derive(Clone, Copy, Default, ValueEnum)]
enum Paging {
    #[default]
    #[value(help = "Page when the grid is taller than the terminal")]
    Auto,
    #[value(help = "Page every grid")]
    Always,
    #[value(help = "Write the grid without paging")]
    Never,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Args)]
#[group(skip)]
#[command(next_help_heading = "Output")]
pub(super) struct Options {
    #[arg(long, global = true, value_enum, help = "Row format, grid on a terminal and JSON lines elsewhere")]
    format: Option<Format>,
    #[arg(long, global = true, value_name = "WHEN", value_enum, default_value_t, help = "Page the grid on a terminal through the in-process pager")]
    paging: Paging,
}

enum Header {
    Pending,
    Written,
}

enum Sink<W: io::Write> {
    Json { output: W, array: Option<(PrettyFormatter<'static>, bool)>, scratch: Vec<u8> },
    Csv { writer: Box<csv::Writer<W>>, columns: Columns, header: Header },
    Grid { table: Box<Table>, columns: Columns },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<W: io::Write> Sink<W> {
    fn start(&mut self) -> io::Result<()> {
        match self {
            Self::Json { output, array: Some((formatter, _)), .. } => formatter.begin_array(output),
            Self::Json { array: None, .. } | Self::Csv { .. } | Self::Grid { .. } => Ok(()),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Csv { writer, .. } => writer.flush(),
            Self::Json { output, .. } => output.flush(),
            Self::Grid { .. } => Ok(()),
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

    fn finish(self, paging: Paging, terminal: bool, stopped: bool, header: &Style) -> Result<(), OutputError> {
        match self {
            mut sink @ (Self::Json { array: None, .. } | Self::Csv { .. }) => sink.flush().map_err(OutputError::from),
            Self::Json { mut output, array: Some((mut formatter, _)), .. } => formatter.end_array(&mut output).and_then(|()| writeln!(output)).and_then(|()| output.flush()).map_err(OutputError::from),
            Self::Grid { table, .. } if table.is_empty() => Ok(()),
            Self::Grid { mut table, columns } => {
                columns.labels().into_iter().for_each(|labels| {
                    table.set_header(labels.map(|name| theme::styled(Cell::new_owned(cells::escaped(Cow::Borrowed(name)).into_owned()), header)));
                });
                suspend_tracing_indicatif(|| render_grid(&table, paging, terminal && !stopped))
            }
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
            Err(error @ (OutputError::Encode { .. } | OutputError::Column { .. } | OutputError::Pager(_) | OutputError::Prompt(_) | OutputError::Worker(_))) => {
                failures.push(E::from(error));
                Ok(())
            }
            Ok(()) => Ok(()),
        }
    }
}

fn render_grid(table: &Table, paging: Paging, available: bool) -> Result<(), OutputError> {
    match paging {
        Paging::Auto | Paging::Always if available => {
            let pager = Pager::new();
            pager.remove_hook(Hook::PostPagerExit, 1)?;
            pager.set_run_no_overflow(matches!(paging, Paging::Always))?;
            pager.set_text(table.lines().format("\n").to_string())?;
            minus::page_all(pager).map_err(OutputError::from)
        }
        Paging::Auto | Paging::Always | Paging::Never => {
            let mut output = anstream::stdout().lock();
            table.lines().try_for_each(|line| writeln!(output, "{line}")).map_err(OutputError::from)
        }
    }
}

pub(super) fn written<R, E, S, F>(Options { format, paging }: Options, header: Style, progress: IndicatifWriter<writer::Stdout>, mut items: TakeUntil<S, F>) -> Result<ExitCode, NEVec<E>>
where
    R: Serialize,
    E: From<OutputError>,
    S: Stream<Item = Result<R, E>> + Unpin,
    F: Future + Unpin,
{
    let stdout = io::stdout();
    let terminal = stdout.is_terminal();
    let header = match AutoStream::choice(&stdout) {
        ColorChoice::Never => Style::new(),
        ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => header,
    };
    let (stdout, default) = if terminal { (EitherWriter::A(progress), Format::Grid) } else { (EitherWriter::B(stdout), Format::Jsonl) };
    let mut sink = match format.unwrap_or(default) {
        Format::Grid => {
            let mut table = Box::new(Table::new());
            table.load_style(presets::UTF8_FULL_CONDENSED).set_content_arrangement(ContentArrangement::Dynamic).enforce_styling();
            Sink::Grid { table, columns: Columns::default() }
        }
        Format::Csv => Sink::Csv { writer: Box::new(csv::WriterBuilder::new().has_headers(false).from_writer(stdout)), columns: Columns::default(), header: Header::Pending },
        Format::Json => Sink::Json { output: stdout, array: Some((PrettyFormatter::new(), true)), scratch: Vec::new() },
        Format::Jsonl => Sink::Json { output: stdout, array: None, scratch: Vec::new() },
    };
    let mut failures = Vec::new();
    let mut numbered = items.by_ref().enumerate();
    let flow = sink.start().map_err(OutputError::from).and_then(|()| {
        executor::block_on(
            stream::poll_fn(|context| match numbered.poll_next_unpin(context) {
                Poll::Ready(Some((row, item))) => Poll::Ready(Some(sink.accept(row, item, &mut failures))),
                Poll::Ready(None) => Poll::Ready(None),
                Poll::Pending => {
                    sink.flush().map_err(OutputError::from)?;
                    Poll::Pending
                }
            })
            .try_collect::<()>(),
        )
    });
    let stopped = items.take_result().is_some();
    drop(items);
    let ended = flow.and_then(|()| sink.finish(paging, terminal, stopped, &header));
    failures.extend(ended.err().filter(|error| !matches!(error, OutputError::Write { source } if source.kind() == io::ErrorKind::BrokenPipe)).map(E::from));
    NEVec::try_from_vec(failures).map_or(Ok(if stopped { ExitCode::TempFail } else { ExitCode::Ok }), Err)
}
