use core::{cmp, iter, mem};
use std::borrow::Cow;

use calamine::{CellType, DataType, Dimensions, Range};
use formualizer_common::{A1ParseError, Coord, CoordError, RelativeCoord};
use formualizer_parse::{TokenStream, TokenSubType, TokenType};
use rust_xlsxwriter::{ExcelDateTime, XlsxError};
use umya_spreadsheet::helper::address::{join_address, split_address};
use umya_spreadsheet::{CellFormula, CellFormulaValues, CellValue, NumberingFormat, Workbook, Worksheet};

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel_date, excel_error, excel_integer, values};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TARGETS]

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target<'name> {
    Area { sheet: usize, bounds: Dimensions },
    Name { name: &'name str, sheet: Option<usize> },
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display, derive_more::Error)]
pub enum Refusal {
    #[display("is not defined")]
    Missing,
    #[display("resolves to more than one name")]
    Ambiguous,
    #[display("refers to an unknown sheet")]
    Sheet,
    #[display("is not one valid cell area")]
    Area,
    #[display("has an invalid coordinate ({_0})")]
    Coordinate(#[error(not(source))] CoordError),
    #[display("has an invalid reference ({_0})")]
    Address(#[error(not(source))] A1ParseError),
    #[display("has an invalid definition at {position} ({reason})")]
    Definition { position: usize, reason: String },
    #[display("is narrower than the block")]
    Width,
    #[display("has insufficient rows for the block or displaced contents")]
    Height,
    #[display("{reason} {area:?}")]
    Overlap { area: Dimensions, reason: Overlap },
    #[display("contains an invalid formula range at row {}, column {} ({reason})", at.0, at.1)]
    FormulaReference { at: (u32, u32), reason: A1ParseError },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Overlap {
    #[display("overwrites covered cells of the merged area")]
    Merged,
    #[display("splits the formula area")]
    Formula,
}

impl From<CoordError> for Refusal {
    fn from(value: CoordError) -> Self {
        match value {
            CoordError::RowOverflow(_) => Self::Height,
            other => Self::Coordinate(other),
        }
    }
}

struct Definition {
    holder: Option<usize>,
    ordinal: usize,
    references: [RelativeCoord; 2],
}

// --- [ROW_INSERTION]

#[derive(Clone, Copy)]
struct RowInsertion {
    after: u32,
    count: u32,
}

impl RowInsertion {
    fn move_row(self, row: u32) -> u32 { row + self.count * u32::from(row > self.after) }

    fn move_reference(self, reference: RelativeCoord) -> Result<RelativeCoord, Refusal> { with_row(reference, self.move_row(reference.row())) }
}

struct FormulaShift {
    target: (u32, u32),
    area: Option<String>,
    inputs: [Option<String>; 2],
}

impl FormulaShift {
    fn prepare(at: (u32, u32), formula: &CellFormula, replaced: Dimensions, insertion: RowInsertion) -> Result<Option<Self>, Refusal> {
        let invalid = |reason| Refusal::FormulaReference { at, reason };
        let shifted = |reference: &str, [start, end]: [RelativeCoord; 2]| {
            let start = insertion.move_reference(start)?;
            let end = insertion.move_reference(end)?;
            Ok::<_, Refusal>(reference.split_once(':').map_or_else(|| start.to_string(), |_| format!("{start}:{end}")))
        };
        let area = match formula.reference() {
            "" => None,
            reference => {
                let [start, end] = endpoints(reference).map_err(invalid)?;
                let area = Dimensions::new((start.row(), start.col()), (end.row(), end.col()));
                let contains = |(row, col)| replaced.contains(row, col);
                let protected = match formula.formula_type() {
                    CellFormulaValues::Array | CellFormulaValues::DataTable => overlap(replaced, area),
                    CellFormulaValues::Shared => contains(at),
                    CellFormulaValues::Normal => false,
                };
                let complete = contains(area.start) && contains(area.end);
                let split = insertion.count > 0 && area.start.0 <= insertion.after && insertion.after < area.end.0;
                ((!protected || complete) && !split).then_some(()).ok_or(Refusal::Overlap { area, reason: Overlap::Formula })?;
                (insertion.move_row(area.end.0) != area.end.0).then(|| shifted(reference, [start, end])).transpose()?
            }
        };
        let relocate = |address| insertion.move_reference(address).map(|value| value.to_string());
        let input = |text| match (insertion.count, text) {
            (0, _) | (_, "") => Ok(None),
            (_, text) => {
                let address = RelativeCoord::try_from_a1(text).map_err(invalid)?;
                (address.row() > insertion.after).then(|| relocate(address)).transpose()
            }
        };
        let inputs = [input(formula.r1())?, input(formula.r2())?];
        Ok((area.is_some() || inputs.iter().any(Option::is_some)).then_some(Self { target: (at.1 + 1, insertion.move_row(at.0) + 1), area, inputs }))
    }

    fn apply(self, sheet: &mut Worksheet) {
        let cell = sheet.cell_value_mut(self.target);
        let shifted = cell.formula_obj().cloned().map(|mut formula| {
            self.area.into_iter().for_each(|address| _ = formula.set_reference(address));
            let [first, second] = self.inputs;
            first.into_iter().for_each(|address| _ = formula.set_r1(address));
            second.into_iter().for_each(|address| _ = formula.set_r2(address));
            formula
        });
        shifted.into_iter().for_each(|formula| _ = cell.set_formula_obj(formula));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn replace<D>(book: &mut Workbook, target: Target<'_>, block: &Range<D>) -> Result<(usize, Dimensions), WorkbooksError>
where D: CellType + DataType {
    let refused = |refusal| WorkbooksError::Edit {
        target: match target {
            Target::Name { name, .. } => name.to_owned(),
            Target::Area { sheet, bounds } => format!("worksheet {sheet}, {:?} through {:?}", bounds.start, bounds.end),
        },
        refusal,
    };
    let (index, replaced, definition) = match target {
        Target::Area { sheet, bounds } => (sheet, Dimensions::new(bounds.start, bounds.end), None),
        Target::Name { name, sheet } => {
            let (index, bounds, definition) = named_area(book, name, sheet).map_err(refused)?;
            (index, bounds, Some(definition))
        }
    };
    (index < book.sheet_count()).ok_or_else(|| refused(Refusal::Sheet))?;
    let Dimensions { start: (top, left), end: (last_row, right) } = replaced;
    Coord::try_new(last_row, right).map_err(|error| refused(Refusal::Coordinate(error)))?;
    (block.width() <= (right - left + 1) as usize).ok_or_else(|| refused(Refusal::Width))?;
    let bottom = top.saturating_add(block.height().saturating_sub(1).saturating_cast()).max(last_row);
    (definition.is_some() || bottom == last_row).ok_or_else(|| refused(Refusal::Height))?;
    Coord::try_new(bottom, right).map_err(|error| refused(Refusal::from(error)))?;
    let bounds = Dimensions { end: (bottom, right), ..replaced };
    let growth = bottom - last_row;
    let insertion = RowInsertion { after: last_row, count: growth };

    let epoch =
        book.date1904().then(|| ExcelDateTime::from_ymd(1904, 1, 1)).transpose().map_err(|source| WorkbooksError::Write { cell: (top, left), source })?.map_or_default(|epoch| epoch.to_excel());
    let replacement = values(block, bounds.start)
        .map(|placed| {
            let (at, value) = placed?;
            editable_value(value, epoch).map(|value| (at, value)).map_err(|source| WorkbooksError::Write { cell: at, source })
        })
        .collect::<Result<Vec<_>, _>>()?;

    let original = book.sheet_mut(index)?;
    merged_areas(original).try_for_each(|mut area| {
        area.start.0 = insertion.move_row(area.start.0);
        area.end.0 = insertion.move_row(area.end.0);
        let starts = bounds.contains(area.start.0, area.start.1);
        let first = replacement.partition_point(|&(at, _)| at.0 < area.start.0);
        let safe = !overlap(bounds, area) || starts && !replacement[first..].iter().take_while(|&&(at, _)| at.0 <= area.end.0).any(|&(at, _)| at != area.start && area.contains(at.0, at.1));
        safe.then_some(()).ok_or_else(|| refused(Refusal::Overlap { area, reason: Overlap::Merged }))
    })?;
    let formula_shifts = original
        .collection_to_hashmap()
        .iter()
        .filter_map(|(&(row, column), cell)| cell.formula_obj().map(|formula| ((row - 1, column - 1), formula)))
        .map(|(at, formula)| FormulaShift::prepare(at, formula, replaced, insertion))
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()
        .map_err(refused)?;

    definition
        .filter(|_| bottom > last_row)
        .map(|Definition { holder, ordinal, references }| {
            let before_insertion = book.sheet_mut(index)?;
            let first_new_row = last_row + 2;
            let last_occupied = iter::once(before_insertion.highest_row())
                .chain(before_insertion.row_dimensions_to_hashmap().keys().copied())
                .chain(before_insertion.tables().iter().map(|table| table.area().1.row_num()))
                .chain(before_insertion.row_breaks().break_list().iter().map(|page_break| page_break.id().saturating_add(1)))
                .chain(merged_areas(before_insertion).map(|area| area.end.0 + 1))
                .max()
                .unwrap_or_default();
            let displaced = last_occupied.saturating_add(growth).saturating_sub(1);
            (last_occupied >= first_new_row).then(|| Coord::try_new(displaced, right)).transpose().map_err(|error| refused(Refusal::from(error)))?;
            let [first, last] = references;
            let (start, end) = match first.row().cmp(&last.row()) {
                cmp::Ordering::Greater => (with_row(first, bottom).map_err(refused)?, last),
                _ => (first, with_row(last, bottom).map_err(refused)?),
            };
            let sheet_name = before_insertion.name().to_owned();
            insert_rows(book, (index, &sheet_name), (first_new_row, growth))?;

            let definitions = match holder {
                Some(owner) => book.sheet_mut(owner)?.defined_names_mut(),
                None => book.defined_names_mut(),
            };
            let defined = &mut definitions[ordinal];
            let before = mem::take(defined);
            defined.set_name(before.name()).add_address(join_address(&sheet_name, &format!("{start}:{end}"))).set_hidden(before.hidden());
            before.has_local_sheet_id().then(|| defined.set_local_sheet_id(before.local_sheet_id()));

            let expanded = book.sheet_mut(index)?;
            shift_metadata(expanded, first_new_row, growth);
            formula_shifts.into_iter().for_each(|shift| shift.apply(expanded));
            let line = expanded.row_dimension(top + 1).cloned();
            let height = line.as_ref().filter(|source| source.custom_height()).map(umya_spreadsheet::Row::height);
            let styles = expanded
                .collection_by_row(top + 1)
                .into_iter()
                .filter_map(|cell| {
                    let column = cell.coordinate().col_num();
                    (left + 1..=right + 1).contains(&column).then(|| (column, cell.style().clone()))
                })
                .collect::<Vec<_>>();
            let apply = |row| {
                line.as_ref().into_iter().for_each(|source| {
                    let dimension = expanded.row_dimension_mut(row);
                    dimension.set_style(source.style().clone());
                });
                height.into_iter().for_each(|value| _ = expanded.row_dimension_mut(row).set_height(value));
                styles.iter().for_each(|(column, style)| _ = expanded.cell_mut((*column, row)).set_style(style.clone()));
            };
            (first_new_row..=bottom + 1).for_each(apply);
            Ok::<_, WorkbooksError>(())
        })
        .transpose()?;

    let sheet = book.sheet_mut(index)?;
    clear(sheet, bounds);
    replacement.into_iter().for_each(|((row, column), (value, format))| {
        let cell = sheet.cell_mut((column + 1, row + 1)).set_cell_value(value);
        format.filter(|_| cell.style().number_format().is_none_or(|existing| existing.format_code() == NumberingFormat::FORMAT_GENERAL)).into_iter().for_each(|id| {
            cell.style_mut().number_format_mut().set_number_format_id(id);
        });
    });
    book.calculation_properties_mut().set_full_calc_on_load(true);
    Ok((index, bounds))
}

// --- [RANGES]

fn named_area(book: &Workbook, name: &str, context: Option<usize>) -> Result<(usize, Dimensions, Definition), Refusal> {
    let sheets = book.sheet_collection_no_check();
    context.is_none_or(|index| index < sheets.len()).ok_or(Refusal::Sheet)?;
    let same_name = |left: &str, right: &str| left.chars().flat_map(char::to_lowercase).eq(right.chars().flat_map(char::to_lowercase));

    let (_, match_at) = iter::once((None, book.defined_names()))
        .chain(sheets.iter().enumerate().map(|(sheet, worksheet)| (Some(sheet), worksheet.defined_names())))
        .flat_map(|(holder, names)| names.iter().enumerate().map(move |(ordinal, defined)| (holder, ordinal, defined)))
        .filter_map(|(holder, ordinal, defined)| {
            same_name(defined.name(), name).then_some(())?;
            let local = defined.has_local_sheet_id().then(|| defined.local_sheet_id().saturating_cast::<usize>());
            let priority = match (context, local) {
                (Some(context), Some(local)) if context != local => None,
                (Some(_), Some(_)) | (None, None) => Some(false),
                (Some(_), None) | (None, Some(_)) => Some(true),
            }?;
            Some((priority, Some((holder, ordinal, defined, local))))
        })
        .reduce(|earlier, candidate| match earlier.0.cmp(&candidate.0) {
            cmp::Ordering::Less => earlier,
            cmp::Ordering::Equal => (earlier.0, None),
            cmp::Ordering::Greater => candidate,
        })
        .ok_or(Refusal::Missing)?;
    let (holder, ordinal, defined, local) = match_at.ok_or(Refusal::Ambiguous)?;
    let definition = defined.address();
    let formula = match definition.trim() {
        address if address.starts_with('=') => Cow::Borrowed(address),
        address => Cow::Owned(format!("={address}")),
    };
    let tokens = TokenStream::new(&formula).map_err(|error| Refusal::Definition { position: error.pos, reason: error.message })?;
    let token = tokens.spans.first().filter(|_| tokens.len() == 1).ok_or(Refusal::Area)?;
    (token.token_type == TokenType::Operand && token.subtype == TokenSubType::Range).then_some(()).ok_or(Refusal::Area)?;
    let (qualifier, address) = split_address(tokens.get(0).ok_or(Refusal::Area)?.value);
    let references = endpoints(address).map_err(Refusal::Address)?;
    let index = match qualifier {
        "" => local.filter(|&index| index < sheets.len()).ok_or(Refusal::Sheet),
        _ => {
            let sheet_name = qualifier.replace("''", "'");
            let mut matching = sheets.iter().enumerate().filter(|(_, sheet)| same_name(sheet.name(), &sheet_name));
            let (index, _) = matching.next().ok_or(Refusal::Sheet)?;
            matching.next().is_none().then_some(index).ok_or(Refusal::Ambiguous)
        }
    }?;
    let [first, last] = references.map(|cell| (cell.row(), cell.col()));
    let bounds = Dimensions::new(first, last);
    Ok((index, bounds, Definition { holder, ordinal, references }))
}

fn endpoints(address: &str) -> Result<[RelativeCoord; 2], A1ParseError> {
    match address.split_once(':') {
        Some((first, last)) => Ok([first.parse()?, last.parse()?]),
        None => address.parse().map(|cell| [cell; 2]),
    }
}

fn with_row(reference: RelativeCoord, row: u32) -> Result<RelativeCoord, Refusal> { RelativeCoord::try_new(row, reference.col(), reference.row_abs(), reference.col_abs()).map_err(Refusal::from) }

const fn overlap(left: Dimensions, right: Dimensions) -> bool { left.start.0 <= right.end.0 && right.start.0 <= left.end.0 && left.start.1 <= right.end.1 && right.start.1 <= left.end.1 }

fn merged_areas(sheet: &Worksheet) -> impl Iterator<Item = Dimensions> + '_ {
    sheet.merge_cells().iter().filter_map(|area| {
        let top = area.coordinate_start_row()?.num().checked_sub(1)?;
        let left = area.coordinate_start_col()?.num().checked_sub(1)?;
        let bottom = area.coordinate_end_row()?.num().checked_sub(1)?;
        let right = area.coordinate_end_col()?.num().checked_sub(1)?;
        Some(Dimensions::new((top, left), (bottom, right)))
    })
}

// --- [CELLS]

fn editable_value(value: Value<'_>, epoch: f64) -> Result<(CellValue, Option<u32>), XlsxError> {
    let format = match value {
        Value::Date(_) => Some(14),
        Value::Time(_) => Some(21),
        Value::DateTime(_) => Some(22),
        Value::Duration(_) => Some(46),
        Value::Number(_) | Value::Integer(_) | Value::Text(_) | Value::Boolean(_) | Value::Error(_) | Value::Empty => None,
    };
    let mut cell = CellValue::default();
    let dated = |serial: f64| (serial >= epoch).then_some(serial - epoch).ok_or_else(|| XlsxError::DateTimeRangeError(format!("{serial} precedes the workbook date epoch")));
    match value.excel()? {
        Value::Integer(value) => cell.set_value_number(excel_integer(value)?),
        Value::Number(value) => cell.set_value_number(value),
        Value::Text(value) => cell.set_value_string(value),
        Value::Boolean(value) => cell.set_value_bool(value),
        Value::Date(value) => cell.set_value_number(dated(excel_date(&value)?.to_excel())?),
        Value::DateTime(value) => cell.set_value_number(dated(excel_date(&value)?.to_excel())?),
        Value::Time(value) => cell.set_value_number(excel_date(&value)?.to_excel()),
        Value::Duration(value) => cell.set_value_number(value.div_duration_f64(DAY)),
        Value::Error(error) => cell.set_error(excel_error(error).into_owned()),
        Value::Empty => cell.set_blank(),
    };
    Ok((cell, format))
}

fn clear(sheet: &mut Worksheet, area: Dimensions) {
    let [start @ (top, left), end @ (bottom, right)] = [area.start, area.end].map(|(row, column)| (row + 1, column + 1));
    let bounds = Dimensions { start, end };
    let cells = sheet.collection_to_hashmap_mut();
    match bounds.len().cmp(&cells.len().saturating_cast::<u64>()) {
        cmp::Ordering::Less => (top..=bottom).flat_map(|row| (left..=right).map(move |column| (row, column))).for_each(|at| {
            cells.get_mut(&at).into_iter().for_each(|cell| _ = cell.set_blank());
        }),
        _ => cells.iter_mut().filter(|&(&(row, column), _)| bounds.contains(row, column)).for_each(|(_, cell)| _ = cell.set_blank()),
    }
}

// --- [ROWS]

fn insert_rows(book: &mut Workbook, (sheet, name): (usize, &str), (first, growth): (u32, u32)) -> Result<(), umya_spreadsheet::XlsxError> {
    book.read_sheet_collection()?;
    let mut names = mem::take(book.defined_names_mut());
    let global = names.len();
    let worksheets = book.sheet_collection_mut()?;
    let other_sheets = worksheets
        .iter_mut()
        .enumerate()
        .filter(|(index, _)| *index != sheet)
        .map(|(index, worksheet)| {
            let local = worksheet.defined_names_mut();
            let count = local.len();
            names.append(local);
            (index, count)
        })
        .collect::<Vec<_>>();
    let home = worksheets[sheet].defined_names_mut();
    let keep = home.len();
    home.append(&mut names);
    let inserted = book.insert_new_row(name, first, growth);
    let mut shifted = book.sheet_mut(sheet)?.defined_names_mut().split_off(keep).into_iter();
    book.defined_names_mut().extend(shifted.by_ref().take(global));
    let owners = book.sheet_collection_mut()?;
    other_sheets.into_iter().for_each(|(index, count)| owners[index].defined_names_mut().extend(shifted.by_ref().take(count)));
    inserted
}

fn shift_metadata(sheet: &mut Worksheet, first_new_row: u32, rows: u32) {
    let shifted = |row: u32| row + rows * u32::from(row >= first_new_row);
    sheet.tables_mut().iter_mut().filter(|table| table.area().1.row_num() >= first_new_row).for_each(|table| {
        let (first, last) = table.area();
        let bounds = ((first.col_num(), shifted(first.row_num())), (last.col_num(), shifted(last.row_num())));
        let totals = table.totals_row_count().max(u32::from(table.totals_row_shown()));
        let last_data_row = last.row_num().saturating_sub(totals);
        table.set_area(bounds);
        let filter = table.auto_filter_mut().range_mut();
        filter.coordinate_start_row_mut().into_iter().for_each(|start| _ = start.set_num(shifted(start.num())));
        filter.coordinate_end_row_mut().into_iter().for_each(|end| {
            let row = end.num();
            let at_totals = row == last_data_row && row == first_new_row - 1;
            end.set_num(shifted(row) + rows * u32::from(at_totals));
        });
    });
    sheet.row_breaks_mut().break_list_mut().iter_mut().for_each(|page_break| {
        page_break.set_id(shifted(page_break.id() + 1) - 1);
    });
}
