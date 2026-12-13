use core::{array, iter};

use calamine::{Data, ExcelDateTime, ExcelDateTimeType, Range, RangeDeserializerBuilder, Reader as _};
use itertools::iproduct;
use jiff::{SignedDuration, civil};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_workbooks::{Uncached, WorkbooksError, fill, open, recalculate, records, writing};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use strum::{IntoStaticStr, VariantArray};
use umya_spreadsheet::{CellRawValue, DefinedName};

// --- [TYPES] ---------------------------------------------------------------------------

trait Generated: Sized {
    const HEADERS: [&'static str; 10];

    fn generated(generator: &mut ChaCha8Rng, row: u32) -> Self;

    fn cells(&self) -> [Data; 10];
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Formula {
    Sum,
    Lookup,
}

impl Formula {
    const fn rates(self) -> u32 {
        match self {
            Self::Sum => 0,
            Self::Lookup => RATES,
        }
    }

    fn inputs(row: u32) -> [f64; 4] { [row % 97 + 1, row % 41 + 1, row % 17, row % 7].map(f64::from) }

    fn formulas(self, row: u32) -> [String; 6] {
        match self {
            Self::Sum => [
                format!("A{row}*B{row}"),
                format!("E{row}+C{row}"),
                format!("SUM(E{row}:F{row})"),
                format!("G{row}-D{row}"),
                format!("H{row}*2"),
                match row {
                    1 => format!("SUM(H{row}:I{row})"),
                    _ => format!("SUM(H{row}:I{row},J{})", row - 1),
                },
            ],
            Self::Lookup => [
                format!("VLOOKUP(A{row},$L$1:$M${RATES},2,FALSE)"),
                format!("E{row}*B{row}"),
                format!("INDEX($M$1:$M${RATES},MATCH(B{row},$L$1:$L${RATES},0))"),
                format!("F{row}+G{row}"),
                format!("H{row}-D{row}"),
                format!("SUM(F{row}:I{row})"),
            ],
        }
    }

    fn evaluated(self, rows: u32) -> Vec<f64> {
        (1..=rows)
            .scan(0.0, |running, row| {
                let [quantity, price, surcharge, discount] = Self::inputs(row);
                Some(match self {
                    Self::Sum => {
                        let cost = quantity * price;
                        let extended = cost + surcharge;
                        let combined = cost + extended;
                        let net = combined - discount;
                        let doubled = net * 2.0;
                        *running += net + doubled;
                        [cost, extended, combined, net, doubled, *running]
                    }
                    Self::Lookup => {
                        let (rated, unit) = (rate(quantity), rate(price));
                        let priced = rated * price;
                        let total = priced + unit;
                        let net = total - discount;
                        [rated, priced, unit, total, net, priced + unit + total + net]
                    }
                })
            })
            .flatten()
            .collect()
    }

    fn book(self, rows: u32) -> umya_spreadsheet::Workbook {
        let mut book = umya_spreadsheet::new_file();
        let sheet = must(book.sheet_mut(0));
        let inputs = (1..=rows).flat_map(|row| iter::zip(1_u32.., Self::inputs(row)).map(move |(column, amount)| ((column, row), amount)));
        let rates = (1..=self.rates()).flat_map(|key| [((12, key), f64::from(key)), ((13, key), rate(f64::from(key)))]);
        inputs.chain(rates).for_each(|(at, amount)| {
            sheet.cell_mut(at).set_value_number(amount);
        });
        (1..=rows).flat_map(|row| iter::zip(5_u32.., self.formulas(row)).map(move |(column, formula)| ((column, row), formula))).for_each(|(at, formula)| {
            sheet.cell_mut(at).set_formula(formula);
        });
        book
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Cells {
    Float,
    Mixed,
}

impl Cells {
    fn block(self, rows: u32) -> Range<Data> {
        match self {
            Self::Float => tabulated(None, &generated::<Measure>(rows)),
            Self::Mixed => tabulated(None, &generated::<Opening>(rows)),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CELLS: [u32; 2] = [2_000, 200_000];
const FILLED: [u32; 2] = [500, 50_000];
const COLUMNS: u32 = 10;
const SPAN: u32 = 5;
const RATES: u32 = 97;
const LOCALE: &str = "en";
const TIMEZONE: &str = "UTC";
const TEMPLATE: &str = "Openings";
const SHADE: &str = "FFD9E1F2";
const SEED: u64 = 11;
const TOLERANCE: f64 = 1.0e-9;
const NOON: civil::DateTime = civil::date(1899, 12, 30).at(12, 0, 0, 0);
const MIDNIGHT: civil::DateTime = civil::date(1899, 12, 30).at(0, 0, 0, 0);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Deserialize)]
struct Measure {
    quantity: f64,
    price: f64,
    surcharge: f64,
    discount: f64,
    cost: f64,
    extended: f64,
    combined: f64,
    net: f64,
    doubled: f64,
    total: f64,
}

impl Generated for Measure {
    const HEADERS: [&'static str; 10] = ["quantity", "price", "surcharge", "discount", "cost", "extended", "combined", "net", "doubled", "total"];

    fn generated(generator: &mut ChaCha8Rng, _row: u32) -> Self {
        let [quantity, price, surcharge, discount, cost, extended, combined, net, doubled, total] = array::from_fn(|_| f64::from(generator.random_range(0..1_000_000_u32)) / 64.0);
        Self { quantity, price, surcharge, discount, cost, extended, combined, net, doubled, total }
    }

    fn cells(&self) -> [Data; 10] { [self.quantity, self.price, self.surcharge, self.discount, self.cost, self.extended, self.combined, self.net, self.doubled, self.total].map(Data::Float) }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
struct Opening {
    width: f64,
    count: i64,
    mark: String,
    rated: bool,
    surveyed: civil::DateTime,
    height: f64,
    level: i64,
    finish: String,
    glazed: bool,
    issued: civil::DateTime,
}

impl Generated for Opening {
    const HEADERS: [&'static str; 10] = ["width", "count", "mark", "rated", "surveyed", "height", "level", "finish", "glazed", "issued"];

    fn generated(generator: &mut ChaCha8Rng, row: u32) -> Self {
        let mut day = || must(NOON.checked_add(SignedDuration::from_hours(24 * generator.random_range(0..3_650_i64))));
        let [surveyed, issued] = [day(), day()];
        Self {
            width: f64::from(generator.random_range(400..3_000_u32)) / 4.0,
            count: generator.random_range(1..48),
            mark: format!("W-{row:06}"),
            rated: generator.random_bool(0.25),
            surveyed,
            height: f64::from(generator.random_range(400..3_000_u32)) / 4.0,
            level: generator.random_range(-2..40),
            finish: format!("finish-{:02}", generator.random_range(0..24_u32)),
            glazed: generator.random_bool(0.5),
            issued,
        }
    }

    fn cells(&self) -> [Data; 10] {
        let serial = |moment: civil::DateTime| Data::DateTime(ExcelDateTime::new(moment.duration_since(MIDNIGHT).as_secs_f64() / 86_400.0, ExcelDateTimeType::DateTime, false));
        [
            Data::Float(self.width),
            Data::Int(self.count),
            Data::String(self.mark.clone()),
            Data::Bool(self.rated),
            serial(self.surveyed),
            Data::Float(self.height),
            Data::Int(self.level),
            Data::String(self.finish.clone()),
            Data::Bool(self.glazed),
            serial(self.issued),
        ]
    }
}

struct Schedule {
    book: umya_spreadsheet::Workbook,
    expected: Vec<f64>,
    rows: u32,
}

impl Schedule {
    fn new(formula: Formula, cells: u32) -> Self {
        let rows = cells / COLUMNS;
        Self { book: formula.book(rows), expected: formula.evaluated(rows), rows }
    }

    fn evaluated(&self, (book, uncached): &(umya_spreadsheet::Workbook, Result<Vec<Uncached>, WorkbooksError>)) -> Result<u64, Refused> {
        Refused::unless(uncached.as_ref().or_refuse("recalculate")?.is_empty(), "every formula caches a result")?;
        let sheet = book.sheet(0).or_refuse("schedule sheet")?;
        let values = iproduct!(1..=self.rows, 5..=COLUMNS)
            .map(|(row, column)| match sheet.cell((column, row)).map(umya_spreadsheet::Cell::raw_value) {
                Some(CellRawValue::Numeric(number)) => Ok(*number),
                _ => Err(Refused::from("formula cell caches a number")),
            })
            .try_collect::<Vec<_>>()?;
        Refused::equal(values.len(), self.expected.len(), "formula cell count")?;
        let deviation = iter::zip(&values, &self.expected).map(|(actual, expected)| (actual - expected).abs()).fold(0.0, f64::max);
        Refused::near(deviation, 0.0, TOLERANCE, "formulas equal the independent schedule")?;
        Ok(digest(values.iter().map(|number| number.to_bits().to_le_bytes())))
    }
}

struct Block {
    range: Range<Data>,
    expected: u64,
}

impl Block {
    fn new(cells: Cells, count: u32) -> Self {
        let range = cells.block(count / COLUMNS);
        Self { expected: digest(range.used_cells().map(|(_, _, datum)| encoded(datum))), range }
    }

    fn written(&self, mut sheet: rust_xlsxwriter::Worksheet) -> (rust_xlsxwriter::Worksheet, Result<(), WorkbooksError>) {
        let written = writing::block(&mut sheet, (0, 0), &self.range);
        (sheet, written)
    }

    fn read_back(&self, (sheet, written): (rust_xlsxwriter::Worksheet, Result<(), WorkbooksError>)) -> Result<u64, Refused> {
        written.or_refuse("worksheet block")?;
        let mut book = rust_xlsxwriter::Workbook::new();
        book.push_worksheet(sheet);
        let bytes = book.save_to_buffer().or_refuse("workbook save")?;
        let range = open(bytes, None).or_refuse("calamine open")?.worksheet_range_at(0).or_refuse("written sheet")?.or_refuse("written range")?;
        let actual = digest(range.used_cells().map(|(_, _, datum)| encoded(datum)));
        Refused::equal(actual, self.expected, "calamine read-back equals the written block").map(|()| actual)
    }
}

struct Rows<R> {
    range: Range<Data>,
    expected: Vec<R>,
    digest: u64,
}

impl<R> Rows<R>
where R: Generated + DeserializeOwned + PartialEq + 'static
{
    fn new(cells: u32) -> Self {
        let expected = generated::<R>(cells / COLUMNS);
        let range = tabulated(Some(R::HEADERS), &expected);
        Self { digest: digest(range.used_cells().map(|(_, _, datum)| encoded(datum))), range, expected }
    }

    fn equal(&self, decoded: &Result<Vec<R>, WorkbooksError>) -> Result<u64, Refused> {
        Refused::unless(*decoded.as_ref().or_refuse("records")? == self.expected, "records equal the generated ones").map(|()| self.digest)
    }

    fn case(id: Id, throughput: Throughput, cells: u32) -> Case {
        Case::per_call(id, throughput, move || Self::new(cells), |rows| rows.range.clone(), |_, range| records(range, &RangeDeserializerBuilder::with_headers(&R::HEADERS)), Self::equal)
    }
}

struct Template {
    book: umya_spreadsheet::Workbook,
    block: Range<Data>,
    sheet: String,
    rows: u32,
}

impl Template {
    fn new(cells: u32) -> Self {
        let rows = cells / SPAN;
        let mut book = umya_spreadsheet::new_file();
        let sheet = must(book.sheet_mut(0));
        let name = sheet.name().to_owned();
        iter::zip(1_u32.., ["Mark", "Width", "Height", "Sill", "Head"]).for_each(|(column, header)| {
            sheet.cell_mut((column, 1)).set_value_string(header);
        });
        (1..=SPAN).for_each(|column| {
            let style = sheet.cell_mut((column, 2)).style_mut();
            style.font_mut().set_bold(true);
            style.set_background_color(SHADE);
        });
        sheet.cell_mut((1, 3)).set_value_string("Total");
        let mut defined = DefinedName::default();
        defined.set_name(TEMPLATE).set_address(format!("{name}!$A$2:$E$2"));
        book.add_defined_names(defined);
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        let mut block = Range::new((0, 0), (rows - 1, SPAN - 1));
        iproduct!(0..rows, 0..SPAN).for_each(|(row, column)| {
            block.set_value(
                (row, column),
                match column {
                    0 => Data::String(format!("W-{row:06}")),
                    _ => Data::Float(f64::from(generator.random_range(400..3_000_u32)) / 4.0),
                },
            );
        });
        Self { book, block, sheet: name, rows }
    }

    fn filled(&self, mut book: umya_spreadsheet::Workbook) -> (umya_spreadsheet::Workbook, Result<(), WorkbooksError>) {
        let filled = fill(&mut book, TEMPLATE, &self.block);
        (book, filled)
    }

    fn styled(&self, (book, filled): &(umya_spreadsheet::Workbook, Result<(), WorkbooksError>)) -> Result<u64, Refused> {
        filled.as_ref().or_refuse("template fill")?;
        let grown = book.defined_names().iter().find(|defined| defined.name() == TEMPLATE).or_refuse("template name")?;
        Refused::equal(grown.address(), format!("{}!$A$2:$E${}", self.sheet, self.rows + 1), "template name grows over the block")?;
        let sheet = book.sheet(0).or_refuse("template sheet")?;
        let values = iproduct!(0..self.rows, 0..SPAN)
            .map(|(row, column)| {
                let cell = sheet.cell((column + 1, row + 2)).or_refuse("filled cell")?;
                let datum = self.block.get_value((row, column)).or_refuse("block cell")?;
                Refused::unless(cell.style().font().is_some_and(umya_spreadsheet::Font::bold) && cell.style().background_color().is_some(), "filled rows keep the template style")?;
                match (cell.raw_value(), datum) {
                    (CellRawValue::String(text), Data::String(expected)) => Refused::unless(&**text == expected.as_str(), "filled text equals the block"),
                    (CellRawValue::Numeric(number), Data::Float(expected)) => Refused::near(*number, *expected, TOLERANCE, "filled number equals the block"),
                    _ => Err(Refused::from("filled cell keeps the block's kind")),
                }
                .map(|()| encoded(datum))
            })
            .try_collect::<Vec<_>>()?;
        Refused::unless(sheet.cell((1, self.rows + 2)).is_some_and(|cell| cell.value() == "Total"), "rows below the template shift down")?;
        Ok(digest(values))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn rate(key: f64) -> f64 { key * 1.5 }

fn generated<R>(rows: u32) -> Vec<R>
where R: Generated {
    let mut generator = ChaCha8Rng::seed_from_u64(SEED);
    (0..rows).map(|row| R::generated(&mut generator, row)).collect()
}

fn tabulated<R>(headers: Option<[&'static str; 10]>, records: &[R]) -> Range<Data>
where R: Generated {
    let rows = headers.map(|names| names.map(|name| Data::String(name.to_owned()))).into_iter().chain(records.iter().map(R::cells)).collect::<Vec<_>>();
    let mut range = Range::new((0, 0), (must(u32::try_from(rows.len())) - 1, COLUMNS - 1));
    iter::zip(0_u32.., rows).flat_map(|(row, cells)| iter::zip(0_u32.., cells).map(move |(column, datum)| ((row, column), datum))).for_each(|(at, datum)| range.set_value(at, datum));
    range
}

fn encoded(datum: &Data) -> String {
    match datum {
        Data::Int(integer) => integer.to_string(),
        Data::Float(number) => number.to_string(),
        Data::String(text) | Data::DateTimeIso(text) | Data::DurationIso(text) => text.clone(),
        Data::Bool(boolean) => boolean.to_string(),
        Data::DateTime(serial) => serial.as_f64().to_string(),
        Data::Error(error) => error.to_string(),
        Data::Empty => String::new(),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let cells = |count: u32| (Size::new(u64::from(count), "cells"), Throughput::Elements(u64::from(count)));
    iproduct!(Formula::VARIANTS, CELLS)
        .map(move |(&formula, count)| {
            let (size, throughput) = cells(count);
            Case::per_call(
                Id::new("workbook-recalculate", formula.into(), size),
                throughput,
                move || Schedule::new(formula, count),
                |schedule| schedule.book.clone(),
                |_, mut book| {
                    let uncached = recalculate(&mut book, LOCALE, TIMEZONE);
                    (book, uncached)
                },
                Schedule::evaluated,
            )
        })
        .chain(iproduct!(Cells::VARIANTS, CELLS).map(move |(&kind, count)| {
            let (size, throughput) = cells(count);
            Case::consumed_per_call(Id::new("workbook-write", kind.into(), size), throughput, move || Block::new(kind, count), |_| rust_xlsxwriter::Worksheet::new(), Block::written, Block::read_back)
        }))
        .chain(iproduct!(Cells::VARIANTS, CELLS).map(move |(&kind, count)| {
            let (size, throughput) = cells(count);
            let id = Id::new("workbook-records", kind.into(), size);
            match kind {
                Cells::Float => Rows::<Measure>::case(id, throughput, count),
                Cells::Mixed => Rows::<Opening>::case(id, throughput, count),
            }
        }))
        .chain(FILLED.into_iter().map(move |count| {
            let (size, throughput) = cells(count);
            Case::per_call(Id::new("workbook-fill", "styled", size), throughput, move || Template::new(count), |template| template.book.clone(), Template::filled, Template::styled)
        }))
}
