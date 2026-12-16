use core::{array, iter};

use calamine::{Data, ExcelDateTime, ExcelDateTimeType, Range, RangeDeserializerBuilder, Reader as _};
use itertools::iproduct;
use jiff::{SignedDuration, civil};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_workbooks::{fill, open, recalculate, records, writing};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use strum::{IntoStaticStr, VariantArray};
use umya_spreadsheet::{CellRawValue, DefinedName};

// --- [TYPES] ---------------------------------------------------------------------------

trait Generated: Sized {
    const KIND: Cells;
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
    fn inputs(row: u32) -> [f64; 4] { [row % 97 + 1, row % 41 + 1, row % 17, row % 7].map(f64::from) }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Cells {
    Float,
    Mixed,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CELLS: [u32; 2] = [2_000, 200_000];
const COLUMNS: u32 = 10;
const SPAN: u32 = 5;
const RATES: u32 = 97;
const TEMPLATE: &str = "Openings";
const SEED: u64 = 11;
const TOLERANCE: f64 = 1.0e-9;
const EPOCH: civil::Date = civil::date(1899, 12, 30);
const FIRST_SURVEY: civil::Date = civil::date(2016, 1, 1);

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
    const KIND: Cells = Cells::Float;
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
    const KIND: Cells = Cells::Mixed;
    const HEADERS: [&'static str; 10] = ["width", "count", "mark", "rated", "surveyed", "height", "level", "finish", "glazed", "issued"];

    fn generated(generator: &mut ChaCha8Rng, row: u32) -> Self {
        let mut day = || must(FIRST_SURVEY.at(12, 0, 0, 0).checked_add(SignedDuration::from_hours(24 * generator.random_range(0..3_650_i64))));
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
        let serial = |moment: civil::DateTime| Data::DateTime(ExcelDateTime::new(moment.duration_since(EPOCH.at(0, 0, 0, 0)).as_secs_f64() / 86_400.0, ExcelDateTimeType::DateTime, false));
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

struct Block {
    expected: u64,
    range: Range<Data>,
}

struct Rows<R> {
    digest: u64,
    range: Range<Data>,
    expected: Vec<R>,
}

impl<R> Rows<R>
where R: Generated + DeserializeOwned + PartialEq + 'static
{
    fn cases() -> impl Iterator<Item = Case> {
        Case::per_call(
            CELLS,
            |count| Id::new("workbook-records", R::KIND.into(), Size::new(u64::from(count), "cells")),
            |count| {
                let expected = generated::<R>(count / COLUMNS);
                let range = tabulated(Some(R::HEADERS), &expected);
                Self { digest: digest(range.used_cells().map(|(_, _, datum)| encoded(datum))), range, expected }
            },
            |rows| rows.range.clone(),
            |_, range| records::<R, _>(range, &RangeDeserializerBuilder::with_headers(&R::HEADERS)),
            |rows, decoded| Refused::unless(*decoded.as_ref().or_refuse("records")? == rows.expected, "records equal the generated ones").map(|()| rows.digest),
        )
    }
}

struct Template {
    book: umya_spreadsheet::Workbook,
    block: Range<Data>,
    sheet: String,
    rows: u32,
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
    let rows = iter::chain(headers.map(|names| names.map(|name| Data::String(name.to_owned()))), records.iter().map(R::cells)).collect::<Vec<_>>();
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
    Case::per_call(
        iproduct!(Formula::VARIANTS, CELLS),
        |(&formula, count)| Id::new("workbook-recalculate", formula.into(), Size::new(u64::from(count), "cells")),
        |(&formula, count)| {
            let rows = count / COLUMNS;
            let mut book = umya_spreadsheet::new_file();
            let sheet = must(book.sheet_mut(0));
            let inputs = (1..=rows).flat_map(|row| iter::zip(iter::zip(1_u32.., iter::repeat(row)), Formula::inputs(row)));
            let rates = match formula {
                Formula::Sum => None,
                Formula::Lookup => Some(1..=RATES),
            };
            inputs.chain(rates.into_iter().flatten().flat_map(|key| [((12, key), f64::from(key)), ((13, key), rate(f64::from(key)))])).for_each(|(at, amount)| {
                _ = sheet.cell_mut(at).set_value_number(amount);
            });
            let (formulas, expected): (Vec<_>, Vec<[f64; 6]>) = match formula {
                Formula::Sum => iter::zip(1..=rows, iter::once(String::new()).chain((1..rows).map(|prior| format!(",J{prior}"))))
                    .scan(0.0, |running, (row, carried)| {
                        let [quantity, price, surcharge, discount] = Formula::inputs(row);
                        let cost = quantity * price;
                        let extended = cost + surcharge;
                        let combined = cost + extended;
                        let net = combined - discount;
                        let doubled = net * 2.0;
                        *running += net + doubled;
                        Some((
                            [format!("A{row}*B{row}"), format!("E{row}+C{row}"), format!("SUM(E{row}:F{row})"), format!("G{row}-D{row}"), format!("H{row}*2"), format!("SUM(H{row}:I{row}{carried})")],
                            [cost, extended, combined, net, doubled, *running],
                        ))
                    })
                    .unzip(),
                Formula::Lookup => (1..=rows)
                    .map(|row| {
                        let [quantity, price, _, discount] = Formula::inputs(row);
                        let (amount, unit) = (rate(quantity), rate(price));
                        let priced = amount * price;
                        let total = priced + unit;
                        let net = total - discount;
                        (
                            [
                                format!("VLOOKUP(A{row},$L$1:$M${RATES},2,FALSE)"),
                                format!("E{row}*B{row}"),
                                format!("INDEX($M$1:$M${RATES},MATCH(B{row},$L$1:$L${RATES},0))"),
                                format!("F{row}+G{row}"),
                                format!("H{row}-D{row}"),
                                format!("SUM(F{row}:I{row})"),
                            ],
                            [amount, priced, unit, total, net, priced + unit + total + net],
                        )
                    })
                    .unzip(),
            };
            iter::zip(1_u32.., formulas)
                .flat_map(|(row, expressions)| iter::zip(iter::zip(5_u32.., iter::repeat(row)), expressions))
                .for_each(|(at, expression)| _ = sheet.cell_mut(at).set_formula(expression));
            Schedule { book, expected: expected.into_flattened(), rows }
        },
        |schedule| schedule.book.clone(),
        |_, mut book| {
            let uncached = recalculate(&mut book, "en", "UTC");
            (book, uncached)
        },
        |schedule, (book, uncached)| {
            Refused::unless(uncached.as_ref().or_refuse("recalculate")?.is_empty(), "every formula caches a result")?;
            let sheet = book.sheet(0).or_refuse("schedule sheet")?;
            let values = iproduct!(1..=schedule.rows, 5..=COLUMNS)
                .map(|(row, column)| sheet.cell((column, row)).and_then(umya_spreadsheet::Cell::value_number).or_refuse("formula cell caches a number"))
                .collect::<Result<Vec<_>, _>>()?;
            Refused::equal(values.len(), schedule.expected.len(), "formula cell count")?;
            let deviation = iter::zip(&values, &schedule.expected).map(|(actual, expected)| (actual - expected).abs()).fold(0.0, f64::max);
            Refused::near(deviation, 0.0, TOLERANCE, "formulas equal the independent schedule")?;
            Ok(digest(values.iter().map(|number| number.to_bits().to_le_bytes())))
        },
    )
    .chain(Case::consumed_per_call(
        iproduct!(Cells::VARIANTS, CELLS),
        |(&kind, count)| Id::new("workbook-write", kind.into(), Size::new(u64::from(count), "cells")),
        |(&kind, count)| {
            let rows = count / COLUMNS;
            let range = match kind {
                Cells::Float => tabulated(None, &generated::<Measure>(rows)),
                Cells::Mixed => tabulated(None, &generated::<Opening>(rows)),
            };
            Block { expected: digest(range.used_cells().map(|(_, _, datum)| encoded(datum))), range }
        },
        |_| rust_xlsxwriter::Worksheet::new(),
        |block, mut sheet| {
            let written = writing::block(&mut sheet, (0, 0), &block.range);
            (sheet, written)
        },
        |block, (sheet, written)| {
            written.or_refuse("worksheet block")?;
            let mut book = rust_xlsxwriter::Workbook::new();
            book.push_worksheet(sheet);
            let bytes = book.save_to_buffer().or_refuse("workbook save")?;
            let range = open(bytes, None).or_refuse("calamine open")?.worksheet_range_at(0).or_refuse("written sheet")?.or_refuse("written range")?;
            let actual = digest(range.used_cells().map(|(_, _, datum)| encoded(datum)));
            Refused::equal(actual, block.expected, "calamine read-back equals the written block").map(|()| actual)
        },
    ))
    .chain(Rows::<Measure>::cases())
    .chain(Rows::<Opening>::cases())
    .chain(Case::per_call(
        [500, 50_000],
        |count| Id::new("workbook-fill", "styled", Size::new(u64::from(count), "cells")),
        |count| {
            let rows = count / SPAN;
            let mut book = umya_spreadsheet::new_file();
            let sheet = must(book.sheet_mut(0));
            let name = sheet.name().to_owned();
            iter::zip(1_u32.., ["Mark", "Width", "Height", "Sill", "Head"]).for_each(|(column, header)| _ = sheet.cell_mut((column, 1)).set_value_string(header));
            (1..=SPAN).for_each(|column| {
                let style = sheet.cell_mut((column, 2)).style_mut();
                _ = style.font_mut().set_bold(true);
                _ = style.set_background_color("FFD9E1F2");
            });
            _ = sheet.cell_mut((1, 3)).set_value_string("Total");
            let mut defined = DefinedName::default();
            _ = defined.set_name(TEMPLATE).set_address(format!("{name}!$A$2:$E$2"));
            book.add_defined_names(defined);
            let mut generator = ChaCha8Rng::seed_from_u64(SEED);
            let mut block = Range::new((0, 0), (rows - 1, SPAN - 1));
            (0..rows).for_each(|row| block.set_value((row, 0), Data::String(format!("W-{row:06}"))));
            iproduct!(0..rows, 1..SPAN).for_each(|(row, column)| block.set_value((row, column), Data::Float(f64::from(generator.random_range(400..3_000_u32)) / 4.0)));
            Template { book, block, sheet: name, rows }
        },
        |template| template.book.clone(),
        |template, mut book| {
            let filled = fill(&mut book, TEMPLATE, &template.block);
            (book, filled)
        },
        |template, (book, filled)| {
            filled.as_ref().or_refuse("template fill")?;
            let grown = book.defined_names().iter().find(|defined| defined.name() == TEMPLATE).or_refuse("template name")?;
            Refused::equal(grown.address(), format!("{}!$A$2:$E${}", template.sheet, template.rows + 1), "template name grows over the block")?;
            let sheet = book.sheet(0).or_refuse("template sheet")?;
            let values = iproduct!(0..template.rows, 0..SPAN)
                .map(|(row, column)| {
                    let cell = sheet.cell((column + 1, row + 2)).or_refuse("filled cell")?;
                    let datum = template.block.get_value((row, column)).or_refuse("block cell")?;
                    Refused::unless(cell.style().font().is_some_and(umya_spreadsheet::Font::bold) && cell.style().background_color().is_some(), "filled rows keep the template style")?;
                    match (cell.raw_value(), datum) {
                        (CellRawValue::String(text), Data::String(expected)) => Refused::unless(&**text == expected.as_str(), "filled text equals the block"),
                        (CellRawValue::Numeric(number), Data::Float(expected)) => Refused::near(*number, *expected, TOLERANCE, "filled number equals the block"),
                        _ => Err(Refused::from("filled cell keeps the block's kind")),
                    }
                    .map(|()| encoded(datum))
                })
                .collect::<Result<Vec<_>, _>>()?;
            Refused::unless(sheet.cell((1, template.rows + 2)).is_some_and(|cell| cell.value() == "Total"), "rows below the template shift down")?;
            Ok(digest(values))
        },
    ))
}
