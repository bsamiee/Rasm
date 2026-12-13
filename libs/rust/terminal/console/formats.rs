use core::fmt::{self, Write as _};
use core::mem;
use std::io::{self, IsTerminal as _, Write as _};

use anstream::{AutoStream, ColorChoice};
use anstyle::Style;
use clap::{Args, ValueEnum};
use comfy_table::{Cell, CellAlignment, ContentArrangement, Table, presets};
use csv::IntoInnerError;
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

use crate::cells::{self, Columns, Field, Kind, Row};
use crate::{OutputError, theme};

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
pub(crate) struct Options {
    #[arg(long, global = true, value_enum, help = "Row format, grid on a terminal and JSON lines elsewhere")]
    format: Option<Format>,
    #[arg(long, global = true, value_name = "WHEN", value_enum, default_value_t, help = "Page the grid on a terminal through the in-process pager")]
    paging: Paging,
}

enum Sink {
    Jsonl,
    Json { formatter: PrettyFormatter<'static>, first: bool },
    Csv { writer: Box<csv::Writer<Vec<u8>>>, columns: Columns, width: Option<usize> },
    Grid { table: Box<Table>, named: bool, columns: Columns },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn written<R, E, S, F>(Options { format, paging }: Options, header: Style, progress: IndicatifWriter<writer::Stdout>, mut items: TakeUntil<S, F>) -> Result<ExitCode, NEVec<E>>
where
    R: Serialize,
    E: From<OutputError>,
    S: Stream<Item = Result<R, E>> + Unpin,
    F: Future + Unpin,
{
    const BATCH: usize = 256;
    let failed = |source| OutputError::Write { source };
    let cell = |text: &str| {
        Cell::new(fmt::from_fn(|formatter| {
            text.chars().try_for_each(|character| if character.is_control() && character != '\n' { fmt::Display::fmt(&character.escape_default(), formatter) } else { formatter.write_char(character) })
        }))
    };
    let appended = |sink: &mut Sink, scratch: &mut Vec<u8>, row: usize, item: Result<R, E>| -> Result<io::Result<()>, E> {
        let value = item?;
        let unencoded = |source| OutputError::Encode { row, source };
        match sink {
            Sink::Jsonl => {
                serde_json::to_writer(&mut *scratch, &value).map_err(|source| unencoded(source.into()))?;
                Ok(writeln!(scratch))
            }
            Sink::Json { formatter, first } => {
                let opened = formatter.begin_array_value(scratch, *first).map_err(serde_json::Error::io);
                opened.and_then(|()| value.serialize(&mut Serializer::with_formatter(&mut *scratch, formatter.clone()))).map_err(|source| unencoded(source.into()))?;
                *first = false;
                Ok(formatter.end_array_value(scratch))
            }
            Sink::Csv { writer, columns, width } => {
                let Row { named, fields } = cells::flattened(&value, columns).map_err(unencoded)?;
                let labels = match (*width, named) {
                    (None, true) => writer.write_record(columns.names.values().map(Box::as_ref)),
                    (None, false) | (Some(_), _) => Ok(()),
                };
                let width = *width.get_or_insert(columns.names.len());
                let stray = columns.names.values().zip(&fields).skip(width).find_map(|(name, field)| field.as_ref().map(|_| name.to_string()));
                stray.map_or(Ok(()), |name| Err(OutputError::Column { row, name })).inspect_err(|_| columns.names.truncate(width))?;
                let record = (0..width).map(|index| match fields.get(index) {
                    Some(Some(field)) => field.text.as_str(),
                    Some(None) | None => "",
                });
                Ok(labels.and_then(|()| writer.write_record(record)).map_err(io::Error::from))
            }
            Sink::Grid { table, named, columns } => {
                let Row { named: labeled, fields } = cells::flattened(&value, columns).map_err(unencoded)?;
                *named |= labeled;
                table.add_row(fields.into_iter().map(|field| match field {
                    Some(Field { text, kind }) => cell(&text).set_alignment(match kind {
                        Kind::Number => CellAlignment::Right,
                        Kind::Text => CellAlignment::Left,
                    }),
                    None => Cell::new(""),
                }));
                Ok(Ok(()))
            }
        }
    };
    let terminal = io::stdout().is_terminal();
    let mut out = if terminal { EitherWriter::A(progress) } else { EitherWriter::B(io::stdout()) };
    let mut delivered = |scratch: &mut Vec<u8>| {
        let complete = scratch.iter().rposition(|byte| *byte == b'\n');
        complete.map_or(Ok(()), |end| out.write_all(scratch.drain(..=end).as_slice()).and_then(|()| out.flush()))
    };
    let (mut scratch, mut failures) = (Vec::new(), Vec::new());
    let mut sink = match (format, terminal) {
        (Some(Format::Grid), _) | (None, true) => {
            let mut table = Box::new(Table::new());
            table.load_style(presets::UTF8_FULL_CONDENSED).set_content_arrangement(ContentArrangement::Dynamic).enforce_styling();
            Sink::Grid { table, named: false, columns: Columns::default() }
        }
        (Some(Format::Csv), _) => Sink::Csv { writer: Box::new(csv::Writer::from_writer(Vec::new())), columns: Columns::default(), width: None },
        (Some(Format::Json), _) => {
            let mut formatter = PrettyFormatter::new();
            formatter.begin_array(&mut scratch).map_err(failed)?;
            Sink::Json { formatter, first: true }
        }
        (Some(Format::Jsonl), _) | (None, false) => Sink::Jsonl,
    };
    let flow = executor::block_on_stream(items.by_ref().enumerate().ready_chunks(BATCH)).try_fold(scratch, |mut scratch, batch| {
        batch.into_iter().try_for_each(|(row, item)| {
            let mark = scratch.len();
            appended(&mut sink, &mut scratch, row, item).unwrap_or_else(|failure| {
                scratch.truncate(mark);
                failures.push(failure);
                Ok(())
            })
        })?;
        let mut scratch = match &mut sink {
            Sink::Csv { writer, .. } => mem::replace(&mut **writer, csv::Writer::from_writer(scratch)).into_inner().map_err(IntoInnerError::into_error)?,
            Sink::Jsonl | Sink::Json { .. } | Sink::Grid { .. } => scratch,
        };
        delivered(&mut scratch).map(|()| scratch)
    });
    let stopped = items.take_result().is_some();
    drop(items);
    let ended = flow.map_err(failed).and_then(|mut scratch| match sink {
        Sink::Jsonl | Sink::Csv { .. } => Ok(()),
        Sink::Json { mut formatter, .. } => formatter.end_array(&mut scratch).and_then(|()| writeln!(scratch)).and_then(|()| delivered(&mut scratch)).map_err(failed),
        Sink::Grid { table, .. } if table.is_empty() => Ok(()),
        Sink::Grid { mut table, named, columns } => {
            let style = match AutoStream::choice(&io::stdout()) {
                ColorChoice::Never => Style::new(),
                ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => header,
            };
            _ = named.then(|| {
                table.set_header(columns.names.values().map(|name| theme::styled(cell(name), &style)));
            });
            suspend_tracing_indicatif(|| match paging {
                Paging::Auto | Paging::Always if terminal && !stopped =>
                    try bikeshed Result<(), OutputError> {
                        let pager = Pager::new();
                        pager.remove_hook(Hook::PostPagerExit, 1)?;
                        pager.set_run_no_overflow(matches!(paging, Paging::Always))?;
                        pager.set_text(table.to_string())?;
                        minus::page_all(pager)?
                    },
                Paging::Auto | Paging::Always | Paging::Never => writeln!(anstream::stdout(), "{table}").map_err(failed),
            })
        }
    });
    failures.extend(ended.err().filter(|error| !matches!(error, OutputError::Write { source } if source.kind() == io::ErrorKind::BrokenPipe)).map(E::from));
    NEVec::try_from_vec(failures).map_or(Ok(if stopped { ExitCode::TempFail } else { ExitCode::Ok }), Err)
}
