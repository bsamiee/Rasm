use core::task::Poll;
use std::io::{self, IsTerminal as _, Write as _};

use anstream::{AutoStream, ColorChoice};
use anstyle::Style;
use clap::{Args, ValueEnum};
use comfy_table::{Cell, CellAlignment, ContentArrangement, Table, presets};
use futures::stream::TakeUntil;
use futures::{Stream, StreamExt as _, TryStreamExt as _, executor, stream};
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

enum Sink {
    Json { output: EitherWriter<IndicatifWriter<writer::Stdout>, io::Stdout>, array: Option<(PrettyFormatter<'static>, bool)> },
    Csv { writer: Box<csv::Writer<EitherWriter<IndicatifWriter<writer::Stdout>, io::Stdout>>>, columns: Columns, fixed: bool },
    Grid { table: Box<Table>, columns: Columns },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn written<R, E, S, F>(Options { format, paging }: Options, header: Style, progress: IndicatifWriter<writer::Stdout>, mut items: TakeUntil<S, F>) -> Result<ExitCode, NEVec<E>>
where
    R: Serialize,
    E: From<OutputError>,
    S: Stream<Item = Result<R, E>> + Unpin,
    F: Future + Unpin,
{
    let (mut scratch, mut failures) = (Vec::new(), Vec::new());
    let failed = |source| OutputError::Write { source };
    let empty_cell = || Cell::new("").set_alignment(CellAlignment::Left);
    let mut appended = |sink: &mut Sink, row: usize, value: R| -> Result<io::Result<()>, E> {
        let unencoded = |source| OutputError::Encode { row, source };
        let json_error = |source: serde_json::Error| unencoded(source.into());
        match sink {
            Sink::Json { output, array } => {
                scratch.clear();
                match array {
                    Some((formatter, first)) => {
                        formatter.begin_array_value(&mut scratch, *first).map_err(failed)?;
                        value.serialize(&mut Serializer::with_formatter(&mut scratch, formatter.clone())).map_err(json_error)?;
                        formatter.end_array_value(&mut scratch).map_err(failed)?;
                        *first = false;
                    }
                    None => {
                        serde_json::to_writer(&mut scratch, &value).map_err(json_error)?;
                        scratch.push(b'\n');
                    }
                }
                Ok(output.write_all(&scratch))
            }
            Sink::Csv { writer, columns, fixed } => {
                columns.fill(&value, row, *fixed)?;
                let labels = (!core::mem::replace(fixed, true)).then(|| columns.labels()).flatten().map_or(Ok(()), |labels| writer.write_record(labels));
                Ok(labels.and_then(|()| writer.serialize(&*columns)).map_err(io::Error::from))
            }
            Sink::Grid { table, columns } => {
                columns.fill(&value, row, false)?;
                table.add_row(columns.fields.drain(..).map(|field| field.map_or_else(empty_cell, Cell::from)));
                Ok(Ok(()))
            }
        }
    };
    let stdout = io::stdout();
    let terminal = stdout.is_terminal();
    let (stdout, default) = if terminal { (EitherWriter::A(progress), Format::Grid) } else { (EitherWriter::B(stdout), Format::Jsonl) };
    let mut sink = match format.unwrap_or(default) {
        Format::Grid => {
            let mut table = Box::new(Table::new());
            table.load_style(presets::UTF8_FULL_CONDENSED).set_content_arrangement(ContentArrangement::Dynamic).enforce_styling();
            Sink::Grid { table, columns: Columns::default() }
        }
        Format::Csv => Sink::Csv { writer: Box::new(csv::WriterBuilder::new().has_headers(false).from_writer(stdout)), columns: Columns::default(), fixed: false },
        Format::Json => Sink::Json { output: stdout, array: Some((PrettyFormatter::new(), true)) },
        Format::Jsonl => Sink::Json { output: stdout, array: None },
    };
    let flush = |target: &mut Sink| match target {
        Sink::Csv { writer, .. } => writer.flush(),
        Sink::Json { output, .. } => output.flush(),
        Sink::Grid { .. } => Ok(()),
    };
    let started = match &mut sink {
        Sink::Json { output, array: Some((formatter, _)) } => formatter.begin_array(output),
        Sink::Json { array: None, .. } | Sink::Csv { .. } | Sink::Grid { .. } => Ok(()),
    };
    let mut numbered = items.by_ref().enumerate();
    let records = stream::poll_fn(|context| match numbered.poll_next_unpin(context) {
        Poll::Ready(Some((row, item))) => Poll::Ready(Some(item.and_then(|value| appended(&mut sink, row, value)).unwrap_or_else(|failure| {
            failures.push(failure);
            Ok(())
        }))),
        Poll::Ready(None) => Poll::Ready(None),
        Poll::Pending => {
            flush(&mut sink)?;
            Poll::Pending
        }
    });
    let flow = started.and_then(|()| executor::block_on(records.try_collect::<()>()));
    let stopped = items.take_result().is_some();
    drop(items);
    let ended = match (flow, sink) {
        (Err(source), _) => Err(failed(source)),
        (Ok(()), mut sink @ (Sink::Json { array: None, .. } | Sink::Csv { .. })) => flush(&mut sink).map_err(failed),
        (Ok(()), Sink::Json { mut output, array: Some((mut formatter, _)) }) => formatter.end_array(&mut output).and_then(|()| writeln!(output)).and_then(|()| output.flush()).map_err(failed),
        (Ok(()), Sink::Grid { table, .. }) if table.is_empty() => Ok(()),
        (Ok(()), Sink::Grid { mut table, columns }) => {
            let style = match AutoStream::choice(&io::stdout()) {
                ColorChoice::Never => Style::new(),
                ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => header,
            };
            columns.labels().into_iter().for_each(|labels| {
                table.set_header(labels.map(|name| theme::styled(Cell::new_owned(cells::escaped(name)), &style)));
            });
            suspend_tracing_indicatif(|| match paging {
                Paging::Auto | Paging::Always if terminal && !stopped => {
                    let pager = Pager::new();
                    pager.remove_hook(Hook::PostPagerExit, 1)?;
                    pager.set_run_no_overflow(matches!(paging, Paging::Always))?;
                    pager.set_text(table.to_string())?;
                    minus::page_all(pager).map_err(OutputError::from)
                }
                Paging::Auto | Paging::Always | Paging::Never => writeln!(anstream::stdout(), "{table}").map_err(failed),
            })
        }
    };
    failures.extend(ended.err().filter(|error| !matches!(error, OutputError::Write { source } if source.kind() == io::ErrorKind::BrokenPipe)).map(E::from));
    NEVec::try_from_vec(failures).map_or(Ok(if stopped { ExitCode::TempFail } else { ExitCode::Ok }), Err)
}
