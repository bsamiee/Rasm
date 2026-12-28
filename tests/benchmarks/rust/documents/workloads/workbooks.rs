use core::{array, iter};
use std::borrow::Cow;

use calamine::{Data, ExcelDateTime, ExcelDateTimeType, Range, Reader as _};
use formualizer_common::LiteralValue;
use itertools::{Either, Itertools as _, iproduct};
use jiff::{SignedDuration, civil};
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_workbooks::reading::{Headers, open, records};
use rasm_workbooks::xlsx::editing::{Target, replace};
use rasm_workbooks::xlsx::evaluation::recalculate;
use rasm_workbooks::{Field, FieldId, FieldKind, Link, RecordId, Sheet, SheetId, Workbook, WorkbookId, Workspace, formulas, xlsx};
use rust_xlsxwriter::IntoExcelDateTime as _;
use serde::Deserialize;
use serde::de::DeserializeOwned;
use strum::{IntoStaticStr, VariantArray};
use umya_spreadsheet::helper::address::join_address;
use umya_spreadsheet::helper::coordinate::coordinate_from_index_with_lock;
use umya_spreadsheet::{CellRawValue, DefinedName};
use uuid::Uuid;

mod wide;

// --- [VALUES] --------------------------------------------------------------------------

const CELLS: [u32; 2] = [2_000, 200_000];
const COLUMNS: usize = 10;
const SEED: u64 = 11;

const RATES: u32 = 97;
const TOLERANCE: f64 = 1.0e-9;

const TEMPLATE: &str = "Openings";
const TEMPLATE_HEADERS: [&str; 5] = ["Mark", "Width", "Height", "Sill", "Head"];

// --- [TYPES] ---------------------------------------------------------------------------

trait Generated: Sized {
    const KIND: &str;
    const HEADERS: [&'static str; COLUMNS];

    fn generated(generator: &mut ChaCha8Rng, row: u32) -> Self;

    fn cells(self) -> [Data; COLUMNS];
}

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
    const HEADERS: [&'static str; COLUMNS] = ["quantity", "price", "surcharge", "discount", "cost", "extended", "combined", "net", "doubled", "total"];

    fn generated(generator: &mut ChaCha8Rng, _row: u32) -> Self {
        let [quantity, price, surcharge, discount, cost, extended, combined, net, doubled, total] = array::from_fn(|_| f64::from(generator.random_range(0..1_000_000_u32)) / 64.0);
        Self { quantity, price, surcharge, discount, cost, extended, combined, net, doubled, total }
    }

    fn cells(self) -> [Data; COLUMNS] { [self.quantity, self.price, self.surcharge, self.discount, self.cost, self.extended, self.combined, self.net, self.doubled, self.total].map(Data::Float) }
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
    const HEADERS: [&'static str; COLUMNS] = ["width", "count", "mark", "rated", "surveyed", "height", "level", "finish", "glazed", "issued"];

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

    fn cells(self) -> [Data; COLUMNS] {
        let serial = |moment: civil::DateTime| Data::DateTime(ExcelDateTime::new(moment.to_excel_serial_date(), ExcelDateTimeType::DateTime, false));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

fn encoded(datum: &Data) -> Cow<'_, [u8]> {
    match datum {
        Data::String(text) | Data::DateTimeIso(text) | Data::DurationIso(text) => Cow::Borrowed(text.as_bytes()),
        datum => Cow::Owned(datum.to_string().into_bytes()),
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [CELL_RANGES]

fn generated<R>(count: u32) -> impl ExactSizeIterator<Item = R>
where R: Generated {
    let mut generator = ChaCha8Rng::seed_from_u64(SEED);
    (0..count / must(u32::try_from(COLUMNS))).map(move |row| R::generated(&mut generator, row))
}

fn tabulated<const WIDTH: usize>(headers: Option<[&str; WIDTH]>, records: impl ExactSizeIterator<Item = [Data; WIDTH]>) -> Range<Data> {
    let height = must(u32::try_from(records.len())) + u32::from(headers.is_some());
    let mut range = Range::new((0, 0), (height - 1, must(u32::try_from(WIDTH)) - 1));
    iter::chain(headers.map(|names| names.map(|name| Data::String(name.to_owned()))), records).enumerate().for_each(|(row, cells)| {
        iter::zip(&mut range[row], cells).for_each(|(target, datum)| *target = datum);
    });
    range
}

// --- [RECALCULATION]

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Formula {
    Sum,
    Lookup,
}

struct Schedule {
    book: umya_spreadsheet::Workbook,
    expected: Vec<[f64; 6]>,
}

impl Schedule {
    fn new((formula, count): (&Formula, u32)) -> Self {
        let mut book = umya_spreadsheet::new_file();
        let sheet = must(book.sheet_mut(0));
        let inputs = (1..=count / must(u32::try_from(COLUMNS))).map(|row| (row, [row % RATES + 1, row % 41 + 1, row % 17, row % 7].map(f64::from)));
        let scheduled = match formula {
            Formula::Sum => Either::Left(inputs.scan(0.0, |running, (row, inputs @ [quantity, price, surcharge, discount])| {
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
                let expressions = [format!("A{row}*B{row}"), format!("E{row}+C{row}"), format!("SUM(E{row}:F{row})"), format!("G{row}-D{row}"), format!("H{row}*2"), balance];
                Some((row, inputs, expressions, [cost, extended, combined, net, doubled, *running]))
            })),
            Formula::Lookup => {
                (1..=RATES).for_each(|key| {
                    let number = f64::from(key);
                    _ = sheet.cell_mut((12, key)).set_value_number(number);
                    _ = sheet.cell_mut((13, key)).set_value_number(rate(number));
                });
                Either::Right(inputs.map(|(row, inputs @ [quantity, price, _, discount])| {
                    let (amount, unit) = (rate(quantity), rate(price));
                    let priced = amount * price;
                    let total = priced + unit;
                    let net = total - discount;
                    let expressions = [
                        format!("VLOOKUP(A{row},$L$1:$M${RATES},2,FALSE)"),
                        format!("E{row}*B{row}"),
                        format!("INDEX($M$1:$M${RATES},MATCH(B{row},$L$1:$L${RATES},0))"),
                        format!("F{row}+G{row}"),
                        format!("H{row}-D{row}"),
                        format!("SUM(F{row}:I{row})"),
                    ];
                    (row, inputs, expressions, [amount, priced, unit, total, net, priced + unit + total + net])
                }))
            }
        };
        let expected = scheduled
            .map(|(row, amounts, expressions, values)| {
                iter::zip(1_u32.., amounts).for_each(|(column, amount)| _ = sheet.cell_mut((column, row)).set_value_number(amount));
                iter::zip(5_u32.., expressions).for_each(|(column, expression)| _ = sheet.cell_mut((column, row)).set_formula(expression));
                values
            })
            .collect();
        Self { book, expected }
    }
}

const fn rate(key: f64) -> f64 { key * 1.5 }

// --- [TEMPLATES]

struct Template {
    book: umya_spreadsheet::Workbook,
    block: Range<Data>,
}

impl Template {
    fn new(count: u32) -> Self {
        let width = must(u32::try_from(TEMPLATE_HEADERS.len()));
        let mut book = umya_spreadsheet::new_file();
        let sheet = must(book.sheet_mut(0));
        iter::zip(1_u32.., TEMPLATE_HEADERS).for_each(|(column, header)| _ = sheet.cell_mut((column, 1)).set_value_string(header));
        (1..=width).for_each(|column| {
            let style = sheet.cell_mut((column, 2)).style_mut();
            _ = style.font_mut().set_bold(true);
            _ = style.set_background_color("FFD9E1F2");
        });
        _ = sheet.cell_mut((1, 3)).set_value_string("Total");
        let mut defined = DefinedName::default();
        _ = defined.set_name(TEMPLATE).set_address(template_address(sheet.name(), width, 2));
        book.add_defined_names(defined);
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        let opening = |row| {
            array::from_fn::<_, { TEMPLATE_HEADERS.len() }, _>(|column| match column {
                0 => Data::String(format!("W-{row:06}")),
                _ => Data::Float(f64::from(generator.random_range(400..3_000_u32)) / 4.0),
            })
        };
        let block = tabulated(None, (0..count / width).map(opening));
        Self { book, block }
    }
}

fn template_address(sheet: &str, width: u32, bottom: u32) -> String {
    let [first, last] = [(1, 2), (width, bottom)].map(|(column, row)| coordinate_from_index_with_lock(column, row, true, true));
    join_address(sheet, &format!("{first}:{last}"))
}

// --- [LINKED RECORDS] ------------------------------------------------------------------

#[derive(Clone)]
struct Ledger {
    workspace: Workspace,
    group_size: u32,
}

impl Ledger {
    const AMOUNT: FieldId = FieldId(Uuid::from_u128(1));
    const TOTAL: FieldId = FieldId(Uuid::from_u128(2));
    const FIRST: RecordId = RecordId(Uuid::from_u128(1));
    const PARENT: RecordId = RecordId(Uuid::nil());

    fn new((count, shared): (u32, bool)) -> Self {
        let group_size = match shared {
            true => count,
            false => 16,
        };
        let owners = SheetId(Uuid::from_u128(1));
        let entries = SheetId(Uuid::from_u128(2));
        let owner = FieldId(Uuid::from_u128(3));
        let note = FieldId(Uuid::from_u128(4));
        let sum = formulas::Formula { expression: "=SUM(Amounts)".to_owned(), bindings: [("Amounts".to_owned(), Self::AMOUNT)].into() };
        let parent = Sheet::new("Accounts", [(Self::TOTAL, Field::new("Balance", FieldKind::Rollup { relation: Link::Reverse(owner).into(), formula: sum }))]);
        let child = Sheet::new("Entries", [
            (Self::AMOUNT, Field::new("Amount", FieldKind::Integer)),
            (owner, Field::new("Account", FieldKind::Link { sheet: owners, many: false })),
            (note, Field::new("Description", FieldKind::Text)),
        ]);
        let mut workspace =
            must(Workspace::new([(WorkbookId(Uuid::from_u128(1)), Workbook::new("Accounts", [(owners, parent)])), (WorkbookId(Uuid::from_u128(2)), Workbook::new("Ledger", [(entries, child)]))]));
        must(workspace.edit(|edit| {
            (0..count / group_size).try_for_each(|index| {
                let id = RecordId(Uuid::from_u128(u128::from(index) << 64));
                edit.insert(owners, id, [])?;
                (1..=group_size).try_for_each(|offset| {
                    let row = RecordId(Uuid::from_u128(u128::from(index * group_size + offset)));
                    edit.insert(entries, row, [(Self::AMOUNT, LiteralValue::Int(1)), (note, LiteralValue::Text(row.to_string()))])?;
                    edit.link(row, owner, id)
                })
            })
        }));
        Self { workspace, group_size }
    }

    fn cases() -> impl Iterator<Item = Case> {
        Case::mutating(
            iproduct!([256, 4_096, 65_536], [false, true]),
            |(count, shared)| {
                Id::new(
                    "workbook-edit",
                    match shared {
                        true => "all-related",
                        false => "fixed-fanout",
                    },
                    Size::new(u64::from(count), "records"),
                )
            },
            Self::new,
            |ledger| ledger.workspace.edit(|edit| edit.set(Self::FIRST, Self::AMOUNT, LiteralValue::Int(7))),
            |ledger, result| {
                let changed = result.as_ref().or_refuse("edit")?;
                Refused::equal(changed.cells.len(), 2, "only the edited and rolled-up fields change")?;
                let rows = changed.cells.get(&Self::TOTAL).or_refuse("rollup changes")?;
                Refused::unless(rows.len() == 1 && rows.contains(&Self::PARENT), "only related parent changes")?;
                let total = ledger.workspace.value(Self::PARENT, Self::TOTAL).or_refuse("rolled-up balance")?.as_serial_number().or_refuse("numeric total")?;
                Refused::equal(total, f64::from(ledger.group_size + 6), "edited sum")?;
                Ok(digest([total.to_le_bytes()]))
            },
        )
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::per_call(
        iproduct!(Formula::VARIANTS, CELLS),
        |(&formula, count)| Id::new("workbook-recalculate", formula.into(), Size::new(u64::from(count), "cells")),
        Schedule::new,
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
    .chain(Ledger::cases())
    .chain(wide::cases())
    .chain(Case::per_call(
        [500, 50_000],
        |count| Id::new("workbook-fill", "styled", Size::new(u64::from(count), "cells")),
        Template::new,
        |template| template.book.clone(),
        |template, mut book| {
            let filled = replace(&mut book, Target::Name { name: TEMPLATE, sheet: None }, &template.block);
            (book, filled)
        },
        |template, (book, filled)| {
            filled.as_ref().or_refuse("template fill")?;
            let grown = book.defined_names().iter().find(|defined| defined.name() == TEMPLATE).or_refuse("template name")?;
            let sheet = book.sheet(0).or_refuse("template sheet")?;
            let [height, width] = <[usize; 2]>::from(template.block.get_size()).map(|length| must(u32::try_from(length)));
            Refused::equal(grown.address(), template_address(sheet.name(), width, height + 1), "template name grows over the block")?;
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
                let expected = generated::<R>(count).collect::<Vec<_>>();
                let range = tabulated(Some(R::HEADERS), expected.iter().cloned().map(R::cells));
                Self { digest: digest(range.used_cells().map(|(_, _, datum)| encoded(datum))), range, expected }
            },
            |rows| rows.range.clone(),
            |_, range| records::<R>(range, Headers::Selected(&R::HEADERS))?.map_ok(|(_, record)| record).collect::<Result<Vec<_>, _>>(),
            |rows, decoded| Refused::unless(*decoded.as_ref().or_refuse("records")? == rows.expected, "records equal the generated ones").map(|()| rows.digest),
        )
    }
}

fn written<R>() -> impl Iterator<Item = Case>
where R: Generated {
    Case::consumed_per_call(
        CELLS,
        |count| Id::new("workbook-write", R::KIND, Size::new(u64::from(count), "cells")),
        |count| tabulated(None, generated::<R>(count).map(R::cells)),
        |_| rust_xlsxwriter::Worksheet::new(),
        |block, mut sheet| {
            let written = xlsx::block(&mut sheet, (0, 0), block);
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
