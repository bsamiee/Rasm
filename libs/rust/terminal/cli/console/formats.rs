use core::iter;
use std::io::{self, IsTerminal as _, Write as _};

use anstream::{AutoStream, ColorChoice};
use anstyle::Style;
use clap::{Args, ValueEnum};
use comfy_table::{Cell, CellAlignment, ContentArrangement, Table, presets};
use futures::stream::TakeUntil;
use futures::{Stream, StreamExt as _, executor};
use minus::Pager;
use minus::hooks::Hook;
use nonempty_collections::NEVec;
use serde::Serialize;
use serde_json::Serializer;
use serde_json::ser::{Formatter as _, PrettyFormatter};
use sysexits::ExitCode;
use tracing_indicatif::{IndicatifWriter, suspend_tracing_indicatif, writer};
use tracing_subscriber::fmt::writer::EitherWriter;

use super::cells::{self, Columns, Row};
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
    #[value(help = "One JSON object per line")]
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

enum Sink<W: io::Write> {
    Json { output: W, array: Option<(PrettyFormatter<'static>, bool)> },
    Csv { writer: Box<csv::Writer<W>>, columns: Columns, width: Option<usize> },
    Grid { table: Box<Table>, named: bool, columns: Columns },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn written<R, E, S, F>(Options { format, paging }: Options, header: Style, progress: IndicatifWriter<writer::Stdout>, mut items: TakeUntil<S, F>) -> Result<ExitCode, NEVec<E>>
where
    R: Serialize,
    E: From<OutputError>,
    S: Stream<Item = Result<R, E>> + Unpin,
    F: Future + Unpin,
{
    const BATCH: usize = 256;
    fn delivered(output: &mut impl io::Write, scratch: &mut Vec<u8>) -> io::Result<()> {
        output.write_all(scratch).and_then(|()| output.flush())?;
        scratch.clear();
        Ok(())
    }
    const fn csv_field(field: Option<&cells::Field>) -> &str {
        match field {
            Some(field) => field.text.as_str(),
            None => "",
        }
    }
    let empty_cell = || Cell::new("").set_alignment(CellAlignment::Left);
    let failed = |source| OutputError::Write { source };
    let appended = |sink: &mut Sink<_>, scratch: &mut Vec<u8>, row: usize, item: Result<R, E>| -> Result<io::Result<()>, E> {
        let value = item?;
        let unencoded = |source| OutputError::Encode { row, source };
        match sink {
            Sink::Json { array: None, .. } => {
                serde_json::to_writer(&mut *scratch, &value).map_err(|source| unencoded(source.into()))?;
                Ok(writeln!(scratch))
            }
            Sink::Json { array: Some((formatter, first)), .. } => {
                let opened = formatter.begin_array_value(scratch, *first).map_err(serde_json::Error::io);
                opened.and_then(|()| value.serialize(&mut Serializer::with_formatter(&mut *scratch, formatter.clone()))).map_err(|source| unencoded(source.into()))?;
                *first = false;
                Ok(formatter.end_array_value(scratch))
            }
            Sink::Csv { writer, columns, width } => {
                let Row { named, fields } = cells::flattened(&value, columns).map_err(unencoded)?;
                let labeled = width.is_none() && named;
                let established = *width.get_or_insert(columns.names.len());
                let stray = columns.names.values().zip(&fields).skip(established).find(|(_, field)| field.is_some()).map(|(name, _)| OutputError::Column { row, name: name.to_string() });
                columns.names.truncate(established);
                stray.map_or(Ok(()), Err)?;
                let labels = labeled.then(|| writer.write_record(columns.names.values().map(Box::as_ref))).transpose();
                let record = fields.iter().map(Option::as_ref).map(csv_field).chain(iter::repeat("")).take(established);
                Ok(labels.and_then(|_| writer.write_record(record)).map_err(io::Error::from))
            }
            Sink::Grid { table, named, columns } => {
                let Row { named: labeled, fields } = cells::flattened(&value, columns).map_err(unencoded)?;
                *named |= labeled;
                table.add_row(fields.into_iter().map(|field| field.map_or_else(empty_cell, Cell::from)));
                Ok(Ok(()))
            }
        }
    };
    let terminal = io::stdout().is_terminal();
    let stdout = if terminal { EitherWriter::A(progress) } else { EitherWriter::B(io::stdout()) };
    let (mut scratch, mut failures) = (Vec::new(), Vec::new());
    let mut sink = match (format, terminal) {
        (Some(Format::Grid), _) | (None, true) => {
            let mut table = Box::new(Table::new());
            table.load_style(presets::UTF8_FULL_CONDENSED).set_content_arrangement(ContentArrangement::Dynamic).enforce_styling();
            Sink::Grid { table, named: false, columns: Columns::default() }
        }
        (Some(Format::Csv), _) => Sink::Csv { writer: Box::new(csv::Writer::from_writer(stdout)), columns: Columns::default(), width: None },
        (Some(Format::Json), _) => {
            let mut formatter = PrettyFormatter::new();
            formatter.begin_array(&mut scratch).map_err(failed)?;
            Sink::Json { output: stdout, array: Some((formatter, true)) }
        }
        (Some(Format::Jsonl), _) | (None, false) => Sink::Json { output: stdout, array: None },
    };
    let flow = executor::block_on_stream(items.by_ref().enumerate().ready_chunks(BATCH)).try_for_each(|batch| {
        batch.into_iter().try_for_each(|(row, item)| {
            let mark = scratch.len();
            appended(&mut sink, &mut scratch, row, item).unwrap_or_else(|failure| {
                scratch.truncate(mark);
                failures.push(failure);
                Ok(())
            })
        })?;
        match &mut sink {
            Sink::Csv { writer, .. } => writer.flush(),
            Sink::Json { output, .. } => delivered(output, &mut scratch),
            Sink::Grid { .. } => Ok(()),
        }
    });
    let stopped = items.take_result().is_some();
    drop(items);
    let ended = match (flow, sink) {
        (Err(source), _) => Err(failed(source)),
        (Ok(()), Sink::Json { array: None, .. } | Sink::Csv { .. }) => Ok(()),
        (Ok(()), Sink::Json { mut output, array: Some((mut formatter, _)) }) =>
            formatter.end_array(&mut scratch).and_then(|()| writeln!(scratch)).and_then(|()| delivered(&mut output, &mut scratch)).map_err(failed),
        (Ok(()), Sink::Grid { table, .. }) if table.is_empty() => Ok(()),
        (Ok(()), Sink::Grid { mut table, named, columns }) => {
            let style = match AutoStream::choice(&io::stdout()) {
                ColorChoice::Never => Style::new(),
                ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => header,
            };
            named.then(|| table.set_header(columns.names.values().map(|name| theme::styled(Cell::new(cells::escaped(name)), &style))));
            suspend_tracing_indicatif(|| match paging {
                Paging::Auto | Paging::Always if terminal && !stopped => {
                    let pager = Pager::new();
                    [pager.remove_hook(Hook::PostPagerExit, 1), pager.set_run_no_overflow(matches!(paging, Paging::Always)), pager.set_text(table.to_string()), minus::page_all(pager)]
                        .into_iter()
                        .collect::<Result<(), _>>()
                        .map_err(OutputError::from)
                }
                Paging::Auto | Paging::Always | Paging::Never => writeln!(anstream::stdout(), "{table}").map_err(failed),
            })
        }
    };
    failures.extend(ended.err().filter(|error| !matches!(error, OutputError::Write { source } if source.kind() == io::ErrorKind::BrokenPipe)).map(E::from));
    NEVec::try_from_vec(failures).map_or(Ok(if stopped { ExitCode::TempFail } else { ExitCode::Ok }), Err)
}
