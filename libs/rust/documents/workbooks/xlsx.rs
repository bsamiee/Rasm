use std::sync::LazyLock;

use calamine::{CellErrorType, CellType, DataType, Range};
use formualizer_common::{DateSystem, max_excel_serial_for};
use rust_xlsxwriter::{ColNum, Format, Formula, IntoExcelData, RowNum, Worksheet, XlsxError};
use xlsx_intact::CellRef;

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel_date, excel_error, excel_integer, values};

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "editing")]
pub mod editing;
#[cfg(feature = "calculation")]
pub mod evaluation;
mod preservation;
pub mod printing;
pub mod records;
mod tables;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

fn epoch_offset(system: DateSystem) -> f64 { max_excel_serial_for(DateSystem::Excel1900) - max_excel_serial_for(system) }

impl Value<'_> {
    fn writable(self) -> Result<Self, XlsxError> {
        match self.excel()? {
            Self::Integer(value) => excel_integer(value).map(Self::Number),
            Self::Date(value) => excel_date(&value).map(|_| self),
            Self::DateTime(value) => excel_date(&value).map(|_| self),
            Self::Error(
                CellErrorType::Div0 | CellErrorType::NA | CellErrorType::Name | CellErrorType::Null | CellErrorType::Num | CellErrorType::Ref | CellErrorType::Value | CellErrorType::GettingData,
            ) => Ok(self),
            Self::Error(error) => Err(XlsxError::ParameterError(format!("XLSX writer cannot encode the cell error {error}"))),
            value @ (Self::Number(_) | Self::Text(_) | Self::Boolean(_) | Self::Time(_) | Self::Duration(_) | Self::Empty) => Ok(value),
        }
    }

    fn put<'sheet>(self, sheet: &'sheet mut Worksheet, (row, col): (RowNum, ColNum), format: Option<&Format>) -> Result<&'sheet mut Worksheet, XlsxError> {
        static DATE: LazyLock<Format> = LazyLock::new(|| Format::new().set_num_format_index(14));
        static TIME: LazyLock<Format> = LazyLock::new(|| Format::new().set_num_format_index(21));
        static DATETIME: LazyLock<Format> = LazyLock::new(|| Format::new().set_num_format("yyyy-mm-dd hh:mm:ss"));
        static DURATION: LazyLock<Format> = LazyLock::new(|| Format::new().set_num_format_index(46));
        let at = (row, col);
        match self {
            Self::Integer(value) => put(sheet, at, excel_integer(value)?, format),
            Self::Number(value) => put(sheet, at, value, format),
            Self::Text(value) => put(sheet, at, value, format),
            Self::Boolean(value) => put(sheet, at, value, format),
            Self::Date(value) => sheet.write_datetime_with_format(row, col, value, format.unwrap_or_else(|| &DATE)),
            Self::Time(value) => sheet.write_datetime_with_format(row, col, value, format.unwrap_or_else(|| &TIME)),
            Self::DateTime(value) => sheet.write_datetime_with_format(row, col, value, format.unwrap_or_else(|| &DATETIME)),
            Self::Duration(value) => sheet.write_with_format(row, col, value.div_duration_f64(DAY), format.unwrap_or_else(|| &DURATION)),
            Self::Error(error) => {
                let token = excel_error(error);
                put(sheet, at, Formula::new(&token).set_result(token), format)
            }
            Self::Empty => match format {
                Some(format) => sheet.write_blank(row, col, format),
                None => Ok(sheet),
            },
        }
    }
}

impl IntoExcelData for Value<'_> {
    fn write(self, worksheet: &mut Worksheet, row: RowNum, col: ColNum) -> Result<&mut Worksheet, XlsxError> { self.writable()?.put(worksheet, (row, col), None) }

    fn write_with_format<'sheet>(self, worksheet: &'sheet mut Worksheet, row: RowNum, col: ColNum, format: &Format) -> Result<&'sheet mut Worksheet, XlsxError> {
        self.writable()?.put(worksheet, (row, col), Some(format))
    }
}

fn put<'sheet>(sheet: &'sheet mut Worksheet, (row, col): (RowNum, ColNum), value: impl IntoExcelData, format: Option<&Format>) -> Result<&'sheet mut Worksheet, XlsxError> {
    match format {
        None => sheet.write(row, col, value),
        Some(format) => sheet.write_with_format(row, col, value, format),
    }
}

// --- [PLACEMENT]

pub fn block<D>(worksheet: &mut Worksheet, origin: (RowNum, ColNum), block: &Range<D>) -> Result<(), WorkbooksError>
where D: CellType + DataType {
    let mut cells = values(block, origin).collect::<Result<Vec<_>, _>>()?;
    cells.iter_mut().try_for_each(|(at, value)| {
        position(*at)?;
        *value = value.writable().map_err(|source| refused(*at, source))?;
        Ok::<_, WorkbooksError>(())
    })?;
    cells.into_iter().try_for_each(|(at, value)| value.put(worksheet, at, None).map(drop).map_err(|source| refused(at, source)))
}

fn position(at @ (row, column): (RowNum, ColNum)) -> Result<(), WorkbooksError> {
    CellRef::new(row, column).map(drop).map_err(|error| match error.kind() {
        xlsx_intact::ErrorKind::InvalidInput(_) => refused(at, XlsxError::RowColumnLimitError),
        _ => WorkbooksError::from(error),
    })
}

fn refused((row, column): (RowNum, ColNum), source: XlsxError) -> WorkbooksError { WorkbooksError::Write { cell: (row, u32::from(column)), source } }

// --- [EXPORTS] -------------------------------------------------------------------------

pub use preservation::{append, replace_ranges, revise};
pub use tables::{rows, table};
