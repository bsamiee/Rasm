use core::{array, iter};
use std::borrow::Cow;

use calamine::{Data, ExcelDateTime, ExcelDateTimeType, Range, RangeDeserializerBuilder, Reader as _};
use itertools::{Itertools as _, iproduct};
use jiff::{SignedDuration, civil};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_workbooks::evaluation::recalculate;
use rasm_workbooks::reading::{open, records};
use rasm_workbooks::templates::fill;
use rasm_workbooks::writing;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use strum::{IntoStaticStr, VariantArray};
use umya_spreadsheet::helper::address::join_address;
use umya_spreadsheet::helper::coordinate::coordinate_from_index_with_lock;
use umya_spreadsheet::{CellRawValue, DefinedName};

// --- [TYPES] ---------------------------------------------------------------------------

trait Generated: Sized {
    const KIND: &str;
    const HEADERS: [&'static str; 10];

    fn generated(generator: &mut ChaCha8Rng, row: u32) -> Self;

    fn cells(self) -> [Data; 10];
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Formula {
    Sum,
    Lookup,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CELLS: [u32; 2] = [2_000, 200_000];
const COLUMNS: u32 = 10;
const RATES: u32 = 97;
const TEMPLATE: &str = "Openings";
const TEMPLATE_HEADERS: [&str; 5] = ["Mark", "Width", "Height", "Sill", "Head"];
const SEED: u64 = 11;
const TOLERANCE: f64 = 1.0e-9;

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
    const KIND: &str = "float";
    const HEADERS: [&'static str; 10] = ["quantity", "price", "surcharge", "discount", "cost", "extended", "combined", "net", "doubled", "total"];

    fn generated(generator: &mut ChaCha8Rng, _row: u32) -> Self {
        let [quantity, price, surcharge, discount, cost, extended, combined, net, doubled, total] = array::from_fn(|_| f64::from(generator.random_range(0..1_000_000_u32)) / 64.0);
        Self { quantity, price, surcharge, discount, cost, extended, combined, net, doubled, total }
    }

    fn cells(self) -> [Data; 10] { [self.quantity, self.price, self.surcharge, self.discount, self.cost, self.extended, self.combined, self.net, self.doubled, self.total].map(Data::Float) }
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
    const KIND: &str = "mixed";
    const HEADERS: [&'static str; 10] = ["width", "count", "mark", "rated", "surveyed", "height", "level", "finish", "glazed", "issued"];

    fn generated(generator: &mut ChaCha8Rng, row: u32) -> Self {
        let mut day = || must(civil::date(2016, 1, 1).at(12, 0, 0, 0).checked_add(SignedDuration::from_hours(24 * generator.random_range(0..3_650_i64))));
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

    fn cells(self) -> [Data; 10] {
        let serial = |moment: civil::DateTime| {
            let date = must(rust_xlsxwriter::ExcelDateTime::from_ymd(moment.year().cast_unsigned(), moment.month().cast_unsigned(), moment.day().cast_unsigned()));
            let datetime = must(date.and_hms(u16::from(moment.hour().cast_unsigned()), moment.minute().cast_unsigned(), moment.second()));
            Data::DateTime(ExcelDateTime::new(datetime.to_excel(), ExcelDateTimeType::DateTime, false))
        };
        [
            Data::Float(self.width),
            Data::Int(self.count),
            Data::String(self.mark),
            Data::Bool(self.rated),
            serial(self.surveyed),
            Data::Float(self.height),
            Data::Int(self.level),
            Data::String(self.finish),
            Data::Bool(self.glazed),
            serial(self.issued),
        ]
    }
}

struct Schedule {
    book: umya_spreadsheet::Workbook,
    expected: Vec<[f64; 6]>,
}

struct Rows<R> {
    digest: u64,
    range: Range<Data>,
    expected: Vec<R>,
}

impl<R> Rows<R>
where R: Generated + Clone + DeserializeOwned + PartialEq + 'static
{
    fn cases() -> impl Iterator<Item = Case> {
        Case::per_call(
            CELLS,
            |count| Id::new("workbook-records", R::KIND, Size::new(u64::from(count), "cells")),
            |count| {
                let expected = generated::<R>(count / COLUMNS).collect::<Vec<_>>();
                let range = tabulated(Some(R::HEADERS), expected.iter().cloned().map(R::cells));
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
}

impl Template {
    fn new(count: u32) -> Self {
        let width = must(u32::try_from(TEMPLATE_HEADERS.len()));
        let mut book = umya_spreadsheet::new_file();
        let sheet = must(book.sheet_mut(0));
        let name = sheet.name().to_owned();
        iter::zip(1_u32.., TEMPLATE_HEADERS).for_each(|(column, header)| _ = sheet.cell_mut((column, 1)).set_value_string(header));
        (1..=width).for_each(|column| {
            let style = sheet.cell_mut((column, 2)).style_mut();
            _ = style.font_mut().set_bold(true);
            _ = style.set_background_color("FFD9E1F2");
        });
        _ = sheet.cell_mut((1, 3)).set_value_string("Total");
        let mut defined = DefinedName::default();
        _ = defined.set_name(TEMPLATE).set_address(template_address(&name, width, 2));
        book.add_defined_names(defined);
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        let opening = |row| {
            array::from_fn::<_, { TEMPLATE_HEADERS.len() }, _>(|column| match column {
                0 => Data::String(format!("W-{row:06}")),
                _ => Data::Float(f64::from(generator.random_range(400..3_000_u32)) / 4.0),
            })
        };
        let block = tabulated(None, (0..count / width).map(opening));
        Self { book, block, sheet: name }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn rate(key: f64) -> f64 { key * 1.5 }

fn generated<R>(rows: u32) -> impl ExactSizeIterator<Item = R>
where R: Generated {
    let mut generator = ChaCha8Rng::seed_from_u64(SEED);
    (0..rows).map(move |row| R::generated(&mut generator, row))
}

fn tabulated<const WIDTH: usize>(headers: Option<[&str; WIDTH]>, records: impl ExactSizeIterator<Item = [Data; WIDTH]>) -> Range<Data> {
    let height = must(u32::try_from(records.len())) + u32::from(headers.is_some());
    let mut range = Range::new((0, 0), (height - 1, must(u32::try_from(WIDTH)) - 1));
    iter::chain(headers.map(|names| names.map(|name| Data::String(name.to_owned()))), records).enumerate().for_each(|(row, cells)| {
        iter::zip(&mut range[row], cells).for_each(|(target, datum)| *target = datum);
    });
    range
}

fn template_address(sheet: &str, width: u32, bottom: u32) -> String {
    let [first, last] = [(1, 2), (width, bottom)].map(|(column, row)| coordinate_from_index_with_lock(column, row, true, true));
    join_address(sheet, &format!("{first}:{last}"))
}

fn encoded(datum: &Data) -> Cow<'_, [u8]> {
    match datum {
        Data::String(text) | Data::DateTimeIso(text) | Data::DurationIso(text) => Cow::Borrowed(text.as_bytes()),
        datum => Cow::Owned(datum.to_string().into_bytes()),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn written<R>() -> impl Iterator<Item = Case>
where R: Generated {
    Case::consumed_per_call(
        CELLS,
        |count| Id::new("workbook-write", R::KIND, Size::new(u64::from(count), "cells")),
        |count| tabulated(None, generated::<R>(count / COLUMNS).map(R::cells)),
        |_| rust_xlsxwriter::Worksheet::new(),
        |block, mut sheet| {
            let written = writing::block(&mut sheet, (0, 0), block);
            (sheet, written)
        },
        |block, (sheet, written)| {
            written.or_refuse("worksheet block")?;
            let mut book = rust_xlsxwriter::Workbook::new();
            book.push_worksheet(sheet);
            let bytes = book.save_to_buffer().or_refuse("workbook save")?;
            let range = open(bytes, None).or_refuse("calamine open")?.worksheet_range_at(0).or_refuse("written sheet")?.or_refuse("written range")?;
            Refused::unless(range.start() == block.start() && range.end() == block.end(), "calamine read-back keeps the written range")?;
            iter::zip(range.cells(), block.cells())
                .map(|((_, _, actual), (_, _, expected))| {
                    let actual_bytes = encoded(actual);
                    let compatible =
                        matches!((actual, expected), (Data::Float(_), Data::Int(_)) | (Data::Int(_), Data::Float(_))) || core::mem::discriminant(actual) == core::mem::discriminant(expected);
                    Refused::unless(compatible && actual_bytes == encoded(expected), "calamine read-back equals the written block").map(|()| actual_bytes)
                })
                .process_results(|cells| digest(cells))
        },
    )
}

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::per_call(
        iproduct!(Formula::VARIANTS, CELLS),
        |(&formula, count)| Id::new("workbook-recalculate", formula.into(), Size::new(u64::from(count), "cells")),
        |(&formula, count)| {
            let rows = count / COLUMNS;
            let mut book = umya_spreadsheet::new_file();
            let sheet = must(book.sheet_mut(0));
            let rates = match formula {
                Formula::Sum => None,
                Formula::Lookup => Some(1..=RATES),
            };
            rates.into_iter().flatten().for_each(|key| {
                _ = sheet.cell_mut((12, key)).set_value_number(f64::from(key));
                _ = sheet.cell_mut((13, key)).set_value_number(rate(f64::from(key)));
            });
            let expected = (1..=rows)
                .scan(0.0, |running, row| {
                    let inputs @ [quantity, price, surcharge, discount] = [row % RATES + 1, row % 41 + 1, row % 17, row % 7].map(f64::from);
                    iter::zip(1_u32.., inputs).for_each(|(column, amount)| _ = sheet.cell_mut((column, row)).set_value_number(amount));
                    let (expressions, values) = match formula {
                        Formula::Sum => {
                            let cost = quantity * price;
                            let extended = cost + surcharge;
                            let combined = cost + extended;
                            let net = combined - discount;
                            let doubled = net * 2.0;
                            *running += net + doubled;
                            let balance = match row {
                                1 => format!("SUM(H{row}:I{row})"),
                                _ => format!("SUM(H{row}:I{row},J{})", row - 1),
                            };
                            ([format!("A{row}*B{row}"), format!("E{row}+C{row}"), format!("SUM(E{row}:F{row})"), format!("G{row}-D{row}"), format!("H{row}*2"), balance], [
                                cost, extended, combined, net, doubled, *running,
                            ])
                        }
                        Formula::Lookup => {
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
                        }
                    };
                    iter::zip(5_u32.., expressions).for_each(|(column, expression)| _ = sheet.cell_mut((column, row)).set_formula(expression));
                    Some(values)
                })
                .collect();
            Schedule { book, expected }
        },
        |schedule| schedule.book.clone(),
        |_, mut book| {
            let uncached = recalculate(&mut book, "en", "UTC");
            (book, uncached)
        },
        |schedule, (book, uncached)| {
            Refused::unless(uncached.as_ref().or_refuse("recalculate")?.is_empty(), "every formula caches a result")?;
            let sheet = book.sheet(0).or_refuse("schedule sheet")?;
            iter::zip(1_u32.., &schedule.expected)
                .flat_map(|(row, expected)| iter::zip(5_u32.., expected).map(move |(column, &value)| ((column, row), value)))
                .map(|(coordinate, expected)| {
                    let actual = sheet.cell(coordinate).and_then(umya_spreadsheet::Cell::value_number).or_refuse("formula cell caches a number")?;
                    Refused::near(actual, expected, TOLERANCE, "formulas equal the independent schedule").map(|()| actual.to_le_bytes())
                })
                .process_results(|values| digest(values))
        },
    )
    .chain(written::<Measure>())
    .chain(written::<Opening>())
    .chain(Rows::<Measure>::cases())
    .chain(Rows::<Opening>::cases())
    .chain(Case::per_call(
        [500, 50_000],
        |count| Id::new("workbook-fill", "styled", Size::new(u64::from(count), "cells")),
        Template::new,
        |template| template.book.clone(),
        |template, mut book| {
            let filled = fill(&mut book, TEMPLATE, &template.block);
            (book, filled)
        },
        |template, (book, filled)| {
            filled.as_ref().or_refuse("template fill")?;
            let grown = book.defined_names().iter().find(|defined| defined.name() == TEMPLATE).or_refuse("template name")?;
            let [height, width] = [template.block.height(), template.block.width()].map(|length| must(u32::try_from(length)));
            Refused::equal(grown.address(), template_address(&template.sheet, width, height + 1), "template name grows over the block")?;
            let sheet = book.sheet(0).or_refuse("template sheet")?;
            let actual = template
                .block
                .cells()
                .map(|(row, column, datum)| {
                    let cell = sheet.cell((must(u32::try_from(column)) + 1, must(u32::try_from(row)) + 2)).or_refuse("filled cell")?;
                    Refused::unless(cell.style().font().is_some_and(umya_spreadsheet::Font::bold) && cell.style().background_color().is_some(), "filled rows keep the template style")?;
                    match (cell.raw_value(), datum) {
                        (CellRawValue::String(text), Data::String(expected)) => Refused::unless(&**text == expected.as_str(), "filled text equals the block"),
                        (CellRawValue::Numeric(number), Data::Float(expected)) => Refused::near(*number, *expected, TOLERANCE, "filled number equals the block"),
                        _ => Err(Refused::from("filled cell keeps the block's kind")),
                    }
                    .map(|()| encoded(datum))
                })
                .process_results(|values| digest(values))?;
            Refused::unless(sheet.cell((1, height + 2)).is_some_and(|cell| cell.value() == "Total"), "rows below the template shift down").map(|()| actual)
        },
    ))
}
