use core::convert::FloatToInt;
use core::fmt::Display;
use core::iter::{self, FusedIterator};
use core::str::FromStr;
use std::collections::{HashMap, HashSet};
use std::io::{Cursor, Read, Seek};

use bytemuck::TransparentWrapper;
use bytes::Bytes;
use calamine::{Cell, CellType, Data, DataRef, DeError, Dimensions, Range, RowDeserializer, Sheets, Table, ToCellDeserializer, open_workbook_auto_from_rs};
use itertools::{Either, Itertools as _};
use msoffice_crypto::Document;
use secrecy::{ExposeSecret as _, SecretString};
use serde_core::de::{DeserializeOwned, Error as _, Unexpected, Visitor};
use serde_core::{Deserializer, forward_to_deserialize_any};
use serde_path_to_error::Segment;

use crate::WorkbooksError;
use crate::cells::Value;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HEADERS]

#[derive(Debug, Clone, Copy, Default)]
pub enum Headers<'header> {
    #[default]
    None,
    FirstRow,
    Selected(&'header [&'header str]),
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum HeaderError {
    #[error("column {0:?} was not found")]
    Missing(String),
    #[error("column {name:?} is ambiguous or repeated at index {column}")]
    Duplicate { name: String, column: usize },
    #[error("column index {column} is outside a table body with {width} columns")]
    OutsideBody { column: usize, width: usize },
}

// --- [DESERIALIZATION]

#[derive(Clone, Default, PartialEq, TransparentWrapper)]
#[repr(transparent)]
struct Checked(Data);

impl CellType for Checked {}

impl<'cell> ToCellDeserializer<'cell> for Checked {
    type Deserializer = Scalar<'cell>;

    fn to_cell_deserializer(&'cell self, pos: (u32, u32)) -> Scalar<'cell> { Scalar { value: &self.0, at: pos } }
    fn is_empty(&self) -> bool { matches!(self.0, Data::Empty) }
}

struct Scalar<'cell> {
    value: &'cell Data,
    at: (u32, u32),
}

impl Scalar<'_> {
    fn native<T>(self, decode: impl for<'value> FnOnce(<Data as ToCellDeserializer<'value>>::Deserializer) -> Result<T, DeError>) -> Result<T, DeError> {
        let value = normalized(self.value, self.at).map_err(DeError::custom)?;
        decode(value.as_ref().unwrap_or(self.value).to_cell_deserializer(self.at))
    }

    fn integer<'de, N, V>(self, visitor: V, visit: fn(V, N) -> Result<V::Value, DeError>) -> Result<V::Value, DeError>
    where
        f64: FloatToInt<N>,
        N: TryFrom<i64, Error: Display> + FromStr<Err: Display>,
        V: Visitor<'de>,
    {
        let value = match self.value {
            Data::Int(number) => N::try_from(*number).map_err(|source| DeError::custom(format_args!("integer {number}: {source}"))),
            Data::Float(number) => number.to_int_checked::<N>().filter(|_| number.fract() == 0.0).ok_or_else(|| DeError::invalid_value(Unexpected::Float(*number), &visitor)),
            Data::String(text) => text.parse::<N>().map_err(|source| DeError::custom(format_args!("numeric text {text:?}: {source}"))),
            Data::Error(err) => Err(DeError::CellError { err: err.clone(), pos: self.at }),
            Data::Bool(value) => Err(DeError::invalid_type(Unexpected::Bool(*value), &visitor)),
            Data::DateTime(_) | Data::DateTimeIso(_) | Data::DurationIso(_) => Err(DeError::invalid_type(Unexpected::Other("date or duration"), &visitor)),
            Data::Empty => Err(DeError::invalid_type(Unexpected::Unit, &visitor)),
        }?;
        visit(visitor, value)
    }
}

impl<'de> Deserializer<'de> for Scalar<'_> {
    type Error = DeError;

    fn deserialize_any<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.native(|native| native.deserialize_any(visitor))
    }

    fn deserialize_bool<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.native(|native| native.deserialize_bool(visitor))
    }

    fn deserialize_bytes<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.native(|native| native.deserialize_bytes(visitor))
    }

    fn deserialize_byte_buf<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.native(|native| native.deserialize_byte_buf(visitor))
    }

    fn deserialize_str<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.native(|native| native.deserialize_str(visitor))
    }

    fn deserialize_string<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.native(|native| native.deserialize_string(visitor))
    }

    fn deserialize_enum<V>(self, name: &'static str, variants: &'static [&'static str], visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.native(|native| native.deserialize_enum(name, variants, visitor))
    }

    fn deserialize_option<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        match self.value {
            Data::Empty => visitor.visit_none(),
            _ => visitor.visit_some(self),
        }
    }

    fn deserialize_newtype_struct<V>(self, _name: &'static str, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        visitor.visit_newtype_struct(self)
    }

    fn deserialize_ignored_any<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        visitor.visit_unit()
    }

    fn deserialize_f32<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        match self.value {
            Data::Int(number) => {
                let narrow = *number as f32;
                (narrow.to_int_checked() == Some(*number)).then_some(narrow).ok_or_else(|| DeError::invalid_value(Unexpected::Signed(*number), &visitor)).and_then(|narrow| visitor.visit_f32(narrow))
            }
            Data::Float(number) => {
                let narrow = number.cast::<f32>();
                (narrow.is_finite() == number.is_finite() && (narrow != 0.0 || *number == 0.0))
                    .then_some(narrow)
                    .ok_or_else(|| DeError::invalid_value(Unexpected::Float(*number), &visitor))
                    .and_then(|narrow| visitor.visit_f32(narrow))
            }
            _ => self.native(|native| native.deserialize_f32(visitor)),
        }
    }

    fn deserialize_f64<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        match self.value {
            Data::Int(number) => {
                let converted = *number as f64;
                let exact = (converted.to_int_checked() == Some(*number)).then_some(converted).ok_or_else(|| DeError::invalid_value(Unexpected::Signed(*number), &visitor))?;
                visitor.visit_f64(exact)
            }
            _ => self.native(|native| native.deserialize_f64(visitor)),
        }
    }

    fn deserialize_i8<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_i8)
    }

    fn deserialize_i16<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_i16)
    }

    fn deserialize_i32<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_i32)
    }

    fn deserialize_i64<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_i64)
    }

    fn deserialize_i128<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_i128)
    }

    fn deserialize_u8<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_u8)
    }

    fn deserialize_u16<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_u16)
    }

    fn deserialize_u32<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_u32)
    }

    fn deserialize_u64<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_u64)
    }

    fn deserialize_u128<V>(self, visitor: V) -> Result<V::Value, DeError>
    where V: Visitor<'de> {
        self.integer(visitor, V::visit_u128)
    }

    forward_to_deserialize_any! { char unit unit_struct seq tuple tuple_struct map struct identifier }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WORKBOOKS]

pub fn open(bytes: impl Into<Bytes>, password: Option<&SecretString>) -> Result<Sheets<Cursor<Bytes>>, WorkbooksError> {
    let bytes = bytes.into();
    let bytes = match password {
        Some(secret) => match msoffice_crypto::classify(&bytes).document {
            Document::ExcelBinary | Document::Excel95Binary => msoffice_crypto::decrypt_binary_office(&bytes, secret.expose_secret()),
            _ => msoffice_crypto::decrypt_ooxml(&bytes, secret.expose_secret()),
        }?
        .into(),
        None => bytes,
    };
    Ok(open_workbook_auto_from_rs(Cursor::new(bytes))?)
}

pub fn cells<'book, Input>(
    book: &'book mut Sheets<Input>,
    name: &str,
    area: Option<Dimensions>,
) -> Result<impl FusedIterator<Item = Result<Cell<DataRef<'book>>, calamine::Error>> + use<'book, Input>, WorkbooksError>
where
    Input: Read + Seek,
{
    let mut sheet = match book {
        Sheets::Xlsx(book) => Ok(Either::Left(book.worksheet_cells_reader(name).map_err(calamine::Error::from)?)),
        Sheets::Xlsb(book) => Ok(Either::Right(book.worksheet_cells_reader(name).map_err(calamine::Error::from)?)),
        Sheets::Xls(_) | Sheets::Ods(_) => Err(WorkbooksError::StreamingUnsupported),
    }?;
    Ok(iter::from_fn(move || {
        match &mut sheet {
            Either::Left(sheet) => sheet.next_cell().map_err(calamine::Error::from),
            Either::Right(sheet) => sheet.next_cell().map_err(calamine::Error::from),
        }
        .transpose()
    })
    .take_while_inclusive(Result::is_ok)
    .filter(move |entry| match (area, entry) {
        (Some(area), Ok(cell)) => {
            let (row, column) = cell.get_position();
            area.contains(row, column)
        }
        _ => true,
    })
    .fuse())
}

// --- [RECORDS]

pub fn records<D>(range: Range<Data>, headers: Headers<'_>) -> Result<impl ExactSizeIterator<Item = Result<(u32, D), WorkbooksError>> + use<D>, WorkbooksError>
where D: DeserializeOwned {
    let heading = match (headers, range.start()) {
        (Headers::None, _) | (Headers::FirstRow | Headers::Selected(_), None) => None,
        (Headers::FirstRow, Some(at)) => Some((at, None)),
        (Headers::Selected(selection), Some(at)) => Some((at, Some(selection))),
    };
    let (first, columns, names) = heading.map_or_else(
        || Ok((0, (0..range.width()).collect(), None)),
        |(at, selection)| {
            let names = headings(&range[0], at, selection)?;
            Ok::<_, WorkbooksError>((1, select(&names, selection).map_err(|source| worksheet_header(at, source))?, Some(names)))
        },
    )?;
    Ok(decoded(range, first, columns, names))
}

pub fn table_records<D>(table: Table<Data>, selection: Option<&[&str]>) -> Result<impl ExactSizeIterator<Item = Result<(u32, D), WorkbooksError>> + use<D>, WorkbooksError>
where D: DeserializeOwned {
    let width = table.data().width();
    let error = |source| WorkbooksError::TableHeader { table: table.name().to_owned(), sheet: table.sheet_name().to_owned(), source };
    let names = table.columns().iter().map(|name| Some(name.trim().to_owned())).collect::<Vec<_>>();
    let columns = select(&names, selection).map_err(error)?;
    columns.iter().find(|&&column| width != 0 && column >= width).map_or(Ok(()), |&column| Err(error(HeaderError::OutsideBody { column, width })))?;
    Ok(decoded(table.into(), 0, columns, Some(names)))
}

fn decoded<D>(range: Range<Data>, first: usize, columns: Vec<usize>, names: Option<Vec<Option<String>>>) -> impl ExactSizeIterator<Item = Result<(u32, D), WorkbooksError>>
where D: DeserializeOwned {
    let (top, left) = range.start().unwrap_or_default();
    let names = names.map(|names| names.into_iter().map(Option::unwrap_or_default).collect::<Vec<_>>());
    (first..range.height()).enumerate().map(move |(index, row_offset)| {
        let row = top + row_offset.saturating_cast::<u32>();
        let cells = &range[row_offset];
        let names = names.as_deref();
        serde_path_to_error::deserialize(RowDeserializer::new(&columns, names, Checked::wrap_slice(cells), (row, left)))
            .map(|value| (row, value))
            .map_err(|error| record_error(index, (row, left), cells, &columns, names, error))
    })
}

fn record_error(index: usize, (row, left): (u32, u32), cells: &[Data], columns: &[usize], names: Option<&[String]>, source: serde_path_to_error::Error<DeError>) -> WorkbooksError {
    let offset = match (source.path().iter().next(), names) {
        (Some(Segment::Seq { index: position }), _) => columns.get(*position).copied(),
        (Some(Segment::Map { key }), Some(names)) => columns.iter().copied().find(|&offset| &names[offset] == key),
        _ => None,
    };
    let column = offset.map(|offset| left + offset.saturating_cast::<u32>());
    let moment = offset.zip(column).and_then(|(offset, column)| Value::from_cell((row, column), &cells[offset]).err());
    moment.unwrap_or_else(|| {
        let source = match (column, source.inner()) {
            (Some(column), DeError::CellError { err, .. }) => serde_path_to_error::Error::new(source.path().clone(), DeError::CellError { err: err.clone(), pos: (row, column) }),
            _ => source,
        };
        WorkbooksError::Record { index, row, column, source }
    })
}

// --- [COLUMNS]

fn headings(cells: &[Data], (row, left): (u32, u32), selection: Option<&[&str]>) -> Result<Vec<Option<String>>, WorkbooksError> {
    cells
        .iter()
        .enumerate()
        .map(|(offset, cell)| {
            let cell_at = (row, left + offset.saturating_cast::<u32>());
            match (cell, selection) {
                (Data::Error(_), Some(_)) => Ok(None),
                (Data::Error(err), None) => Err(WorkbooksError::Header { row, source: DeError::CellError { err: err.clone(), pos: cell_at } }),
                (Data::String(text), _) => Ok(Some(text.trim().to_owned())),
                _ => normalized(cell, cell_at).map(|value| Some(value.as_ref().unwrap_or(cell).to_string())),
            }
        })
        .collect()
}

fn select(names: &[Option<String>], selection: Option<&[&str]>) -> Result<Vec<usize>, HeaderError> {
    let duplicate = |name: &str, column| HeaderError::Duplicate { name: name.to_owned(), column };
    let mut positions = HashMap::with_capacity(names.len());
    names.iter().enumerate().filter_map(|(offset, name)| name.as_deref().map(|name| (offset, name))).for_each(|(offset, name)| {
        positions.entry(name).and_modify(|(_, repeated)| *repeated = Some(offset)).or_insert((offset, None));
    });
    let position = |name: &str| match positions.get(name) {
        Some(&(offset, None)) => Ok(offset),
        Some(&(_, Some(offset))) => Err(duplicate(name, offset)),
        None => Err(HeaderError::Missing(name.to_owned())),
    };
    match selection {
        None => names.iter().filter_map(Option::as_deref).map(position).collect::<Result<Vec<_>, _>>(),
        Some(selection) => {
            let mut selected = HashSet::with_capacity(selection.len());
            selection
                .iter()
                .copied()
                .map(str::trim)
                .map(|name| {
                    let offset = position(name)?;
                    selected.insert(offset).then_some(offset).ok_or_else(|| duplicate(name, offset))
                })
                .collect()
        }
    }
}

fn worksheet_header(at @ (row, left): (u32, u32), source: HeaderError) -> WorkbooksError {
    match source {
        HeaderError::Missing(name) => WorkbooksError::Header { row, source: DeError::HeaderNotFound(name) },
        HeaderError::Duplicate { name, column } => WorkbooksError::DuplicateHeader { name, row, column: left + column.saturating_cast::<u32>() },
        HeaderError::OutsideBody { column, .. } =>
            WorkbooksError::Header { row, source: DeError::CellOutOfRange { try_pos: (row, left.saturating_add(column.saturating_cast::<u32>())), min_pos: at } },
    }
}

fn normalized(cell: &Data, at: (u32, u32)) -> Result<Option<Data>, WorkbooksError> {
    match cell {
        Data::DateTime(_) | Data::DateTimeIso(_) | Data::DurationIso(_) => Value::from_cell(at, cell).map(|value| match value {
            Value::Date(date) => Some(Data::DateTimeIso(date.to_string())),
            Value::Time(time) => Some(Data::DateTimeIso(time.to_string())),
            Value::DateTime(datetime) => Some(Data::DateTimeIso(datetime.to_string())),
            Value::Duration(duration) => Some(Data::DurationIso(duration.to_string())),
            Value::Integer(_) | Value::Number(_) | Value::Text(_) | Value::Boolean(_) | Value::Error(_) | Value::Empty => None,
        }),
        _ => Ok(None),
    }
}
