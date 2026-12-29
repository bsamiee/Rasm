use core::panic::Location;
use std::io::{Cursor, Read, Seek};

use calamine::{Cell, CellLimitExceeded, Data, Range, Reader, Xlsx};
use formualizer_common::LiteralValue;
use rasm_workbooks::{Field, FieldKind};
use rust_xlsxwriter::{Worksheet, XlsxError};
use serde::Serialize;
use serde::de::DeserializeOwned;
use umya_spreadsheet::writer::xlsx;
use umya_spreadsheet::{Workbook, reader};
use zip::ZipArchive;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn roundtrip<T>(value: &T) -> Result<T, Failure>
where T: Serialize + DeserializeOwned {
    rasm_testing::fixtures::decoded(&serde_json::to_vec(value)?).map_err(Failure::from)
}

pub(super) fn compressed_part(bytes: &[u8], part: &str) -> Result<Vec<u8>, Failure> {
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    let mut raw = Vec::new();
    archive.get_raw_by_raw_name(part.as_bytes())?.read_to_end(&mut raw)?;
    Ok(raw)
}

pub(super) fn formula_book(write: impl FnOnce(&mut Worksheet) -> Result<&mut Worksheet, XlsxError>) -> Result<Workbook, Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    write(source.add_worksheet())?;
    Ok(reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?)
}

#[track_caller]
pub(super) fn serialized_sheet(workbook: &Workbook) -> Result<Range<Data>, Failure> {
    let mut bytes = Vec::new();
    xlsx::write_writer(workbook, &mut bytes)?;
    xlsx_sheet(bytes)
}

#[track_caller]
pub(super) fn xlsx_sheet(bytes: Vec<u8>) -> Result<Range<Data>, Failure> { first_sheet(Xlsx::new(Cursor::new(bytes)).map_err(calamine::Error::from)?) }

#[track_caller]
pub(super) fn first_sheet<Input, Source>(mut workbook: Source) -> Result<Range<Data>, Failure>
where
    Input: Read + Seek,
    Source: Reader<Input>,
    calamine::Error: From<Source::Error>,
{
    Ok(workbook.worksheet_range_at(0).ok_or(Location::caller())?.map_err(calamine::Error::from)?)
}

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn text(value: &str) -> LiteralValue { LiteralValue::Text(value.to_owned()) }

pub(super) fn choices<'choice>(values: impl IntoIterator<Item = &'choice str>) -> LiteralValue { LiteralValue::Array(values.into_iter().map(|value| vec![text(value)]).collect()) }

pub(super) fn multi_select<const N: usize>(name: &str, labels: [&str; N]) -> Field { Field::new(name, FieldKind::MultiSelect(labels.map(|label| (label.to_owned(), label.to_owned())).into())) }

pub(super) fn grid((top, left): (u32, u32), rows: impl IntoIterator<Item: IntoIterator<Item = Data>>) -> Result<Range<Data>, CellLimitExceeded> {
    Range::from_sparse((top..).zip(rows).flat_map(|(row, values)| (left..).zip(values).map(move |(column, value)| Cell::new((row, column), value))).collect())
}
