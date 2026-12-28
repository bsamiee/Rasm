use std::collections::BTreeSet;

use formualizer_common::LiteralValue;
use formualizer_common::LiteralValue::{Array, Empty, Int, Text};
use indexmap::IndexMap;
use proptest::collection::vec;
use proptest::strategy::Strategy as _;
use proptest::test_runner::{Config, TestCaseError};
use proptest::{option, prop_assert_eq, prop_oneof, property_test};
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::{Comparison, Filter};
use rasm_workbooks::{Changes, Edit, Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

// --- [FIXTURE] -------------------------------------------------------------------------

const BINS: SheetId = SheetId(Uuid::from_u128(1));
const PRODUCTS: SheetId = SheetId(Uuid::from_u128(2));
const LINES: SheetId = SheetId(Uuid::from_u128(3));
const STOCK_BIN: FieldId = FieldId(Uuid::from_u128(4));
const SKU: FieldId = FieldId(Uuid::from_u128(5));
const SCAN: FieldId = FieldId(Uuid::from_u128(6));
const UNITS: FieldId = FieldId(Uuid::from_u128(7));
const STATUS: FieldId = FieldId(Uuid::from_u128(8));
const PACKED: FieldId = FieldId(Uuid::from_u128(9));
const MATCHED: FieldId = FieldId(Uuid::from_u128(10));
const COUNT: FieldId = FieldId(Uuid::from_u128(11));
const TOTAL: FieldId = FieldId(Uuid::from_u128(12));
const SCORE: FieldId = FieldId(Uuid::from_u128(13));

const BIN_IDS: core::ops::Range<u8> = 0..2;
const ROW_IDS: core::ops::Range<u8> = 0..3;
const LABELS: [&str; 2] = ["Pending", "Released"];

fn record(sheet: SheetId, row: u8) -> RecordId { RecordId(Uuid::from_u128((sheet.0.as_u128() << 8) + u128::from(row))) }

fn formula<const N: usize>(expression: &str, inputs: [(&str, FieldId); N]) -> Formula {
    Formula { expression: expression.into(), bindings: inputs.into_iter().map(|(label, field)| (label.to_owned(), field)).collect() }
}

fn inventory(selected: Relation) -> Result<Workspace, ModelError> {
    let bins = Sheet::new("Bins", [
        (MATCHED, Field::new("Released quantities", FieldKind::Lookup { relation: selected.clone(), field: PACKED })),
        (COUNT, Field::new("Released lines", FieldKind::Count(selected.clone()))),
        (TOTAL, Field::new("Packed units", FieldKind::Rollup { relation: selected, formula: formula("=SUM(Packed)", [("Packed", PACKED)]) })),
        (SCORE, Field::new("Handling effort", FieldKind::Formula(formula("=Total+LineCount", [("Total", TOTAL), ("LineCount", COUNT)])))),
    ]);
    let products = Sheet::new("Products", [(STOCK_BIN, Field::new("Bin", FieldKind::Link { sheet: BINS, many: false })), (SKU, Field::new("Item code", FieldKind::Integer))]);
    let lines = Sheet::new("Dispatch", [
        (SCAN, Field::new("Scanned code", FieldKind::Integer)),
        (UNITS, Field::new("Units", FieldKind::Integer)),
        (STATUS, Field::new("Statuses", FieldKind::MultiSelect(LABELS.map(|key| (key.to_owned(), key.to_owned())).into()))),
        (PACKED, Field::new("Packed units", FieldKind::Formula(formula("=2*SUM(Units)", [("Units", UNITS)])))),
    ]);
    let mut workbook = Workspace::new([
        (WorkbookId(Uuid::from_u128(1)), Workbook::new("Inventory", [(BINS, bins), (PRODUCTS, products)])),
        (WorkbookId(Uuid::from_u128(2)), Workbook::new("Fulfillment", [(LINES, lines)])),
    ])?;
    let mut identifiers = BIN_IDS;
    workbook.edit(|edit| identifiers.try_for_each(|id| edit.insert(BINS, record(BINS, id), [])))?;
    Ok(workbook)
}

// --- [MODEL] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Step {
    Link(u8, Option<u8>),
    Code(u8, Option<u8>),
    Scan(u8, Option<u8>),
    Units(u8, Option<u8>),
    Membership(u8, Option<u8>),
    Move(SheetId, u8, usize),
    Remove(SheetId, u8),
}

#[derive(Default)]
struct Product {
    bin: Option<u8>,
    sku: Option<u8>,
}

#[derive(Default)]
struct Line {
    scan: Option<u8>,
    units: Option<u8>,
    labels: Option<u8>,
}

#[derive(Default)]
struct Ledger {
    products: IndexMap<u8, Product>,
    lines: IndexMap<u8, Line>,
}

impl Ledger {
    fn apply(&mut self, step: Step, workbook: &mut Workspace) -> Result<Changes, ModelError> {
        let present = |sheet, row| match sheet {
            PRODUCTS => self.products.contains_key(&row).then_some(self.products.len()),
            LINES => self.lines.contains_key(&row).then_some(self.lines.len()),
            _ => None,
        };
        let changes = workbook.edit(|edit| match step {
            Step::Link(row, bin) => {
                present(PRODUCTS, row).is_none().then(|| edit.insert(PRODUCTS, record(PRODUCTS, row), [])).transpose()?;
                edit.set_links(record(PRODUCTS, row), STOCK_BIN, bin.map(|id| record(BINS, id)))
            }
            Step::Code(row, value) => cell(edit, PRODUCTS, row, present(PRODUCTS, row), SKU, integer(value)),
            Step::Scan(row, value) => cell(edit, LINES, row, present(LINES, row), SCAN, integer(value)),
            Step::Units(row, value) => cell(edit, LINES, row, present(LINES, row), UNITS, integer(value)),
            Step::Membership(row, labels) => cell(edit, LINES, row, present(LINES, row), STATUS, labels.map_or(Empty, membership)),
            Step::Move(sheet, row, position) => present(sheet, row).map_or(Ok(()), |len| edit.move_to(record(sheet, row), position % len)),
            Step::Remove(sheet, row) => present(sheet, row).map_or(Ok(()), |_| edit.remove(record(sheet, row))),
        })?;
        match step {
            Step::Link(row, bin) => self.products.entry(row).or_default().bin = bin,
            Step::Code(row, sku) => self.products.entry(row).or_default().sku = sku,
            Step::Scan(row, scan) => self.lines.entry(row).or_default().scan = scan,
            Step::Units(row, units) => self.lines.entry(row).or_default().units = units,
            Step::Membership(row, labels) => self.lines.entry(row).or_default().labels = labels,
            Step::Move(sheet, row, position) if sheet == PRODUCTS => move_row(&mut self.products, row, position),
            Step::Move(_, row, position) => move_row(&mut self.lines, row, position),
            Step::Remove(PRODUCTS, row) => _ = self.products.shift_remove(&row),
            Step::Remove(_, row) => _ = self.lines.shift_remove(&row),
        }
        Ok(changes)
    }

    fn stocked(&self, bin: u8) -> Vec<u8> { ROW_IDS.filter(|row| self.products.get(row).is_some_and(|product| product.bin == Some(bin))).collect() }

    fn scanned(&self, code: u8) -> impl Iterator<Item = (u8, &Line)> { ROW_IDS.filter_map(move |row| self.lines.get(&row).filter(|line| line.scan == Some(code)).map(|line| (row, line))) }

    fn released(&self, products: &[u8]) -> Vec<(u8, i32)> {
        let mut seen = BTreeSet::new();
        products
            .iter()
            .filter_map(|row| self.products[row].sku)
            .filter(|&code| seen.insert(code))
            .flat_map(|code| self.scanned(code))
            .filter_map(|(row, line)| line.labels.is_some_and(|labels| labels & 2 != 0).then_some((row, packed(line))))
            .collect()
    }
}

fn move_row<T>(rows: &mut IndexMap<u8, T>, row: u8, destination: usize) { rows.get_index_of(&row).into_iter().for_each(|source| rows.move_index(source, destination % rows.len())); }

fn cell(edit: &mut Edit<'_>, sheet: SheetId, row: u8, present: Option<usize>, field: FieldId, value: LiteralValue) -> Result<(), ModelError> {
    let id = record(sheet, row);
    match present {
        Some(_) => edit.set(id, field, value),
        None => edit.insert(sheet, id, [(field, value)]),
    }
}

fn integer(value: Option<u8>) -> LiteralValue { value.map_or(Empty, |value| Int(i64::from(value))) }

fn packed(line: &Line) -> i32 { i32::from(line.units.unwrap_or_default()) * 2 }

fn membership(bits: u8) -> LiteralValue { Array(LABELS.iter().enumerate().filter(|(bit, _)| bits & (1 << bit) != 0).map(|(_, &label)| vec![Text(label.to_owned())]).collect()) }

// --- [TESTS] ---------------------------------------------------------------------------

fn compare(book: &Workspace, model: &Ledger, selected: &Relation, stage: &str) -> Result<(), TestCaseError> {
    prop_assert_eq!(book.rows(PRODUCTS)?.collect::<Vec<_>>(), model.products.keys().map(|&row| record(PRODUCTS, row)).collect::<Vec<_>>(), "{}", stage);
    prop_assert_eq!(book.rows(LINES)?.collect::<Vec<_>>(), model.lines.keys().map(|&row| record(LINES, row)).collect::<Vec<_>>(), "{}", stage);
    model.products.iter().try_for_each(|(&row, product)| {
        let id = record(PRODUCTS, row);
        prop_assert_eq!(book.value(id, SKU)?, &integer(product.sku), "{} product {} code", stage, row);
        prop_assert_eq!(book.related(id, &Link::Forward(STOCK_BIN).into())?, product.bin.map(|bin| record(BINS, bin)).into_iter().collect::<Vec<_>>(), "{} product {} bin", stage, row);
        let scanned = product.sku.into_iter().flat_map(|code| model.scanned(code)).map(|(line, _)| record(LINES, line)).collect::<Vec<_>>();
        prop_assert_eq!(book.related(id, &Link::Match { from: SKU, to: SCAN }.into())?, scanned, "{} product {} scans", stage, row);
        Ok::<_, TestCaseError>(())
    })?;
    model.lines.iter().try_for_each(|(&row, line)| {
        let id = record(LINES, row);
        prop_assert_eq!(book.value(id, SCAN)?, &integer(line.scan), "{} line {} scan", stage, row);
        prop_assert_eq!(book.value(id, UNITS)?, &integer(line.units), "{} line {} units", stage, row);
        prop_assert_eq!(book.value(id, STATUS)?, &line.labels.map_or(Empty, membership), "{} line {} membership", stage, row);
        prop_assert_eq!(book.value(id, PACKED)?.as_serial_number(), Some(f64::from(packed(line))), "{} line {} packed", stage, row);
        Ok::<_, TestCaseError>(())
    })?;
    let mut bins = BIN_IDS;
    bins.try_for_each(|bin| {
        let id = record(BINS, bin);
        let products = model.stocked(bin);
        let lines = model.released(&products);
        prop_assert_eq!(book.related(id, &Link::Reverse(STOCK_BIN).into())?, products.into_iter().map(|row| record(PRODUCTS, row)).collect::<Vec<_>>(), "{} bin {} products", stage, bin);
        prop_assert_eq!(book.related(id, selected)?, lines.iter().map(|&(row, _)| record(LINES, row)).collect::<Vec<_>>(), "{} bin {} lines", stage, bin);
        let count = i32::try_from(lines.len())?;
        let total = lines.iter().map(|&(_, units)| units).sum::<i32>();
        let lookup = match book.value(id, MATCHED)? {
            Array(rows) => Ok(rows.iter().map(|row| row.iter().map(LiteralValue::as_serial_number).collect::<Vec<_>>()).collect::<Vec<_>>()),
            value => Err(TestCaseError::fail(format!("{stage} bin {bin} lookup returned {value:?}"))),
        }?;
        let numbers = |field| book.value(id, field).map(LiteralValue::as_serial_number);
        prop_assert_eq!(lookup, lines.iter().map(|&(_, units)| vec![Some(f64::from(units))]).collect::<Vec<_>>(), "{} bin {} lookup", stage, bin);
        prop_assert_eq!(book.value(id, COUNT)?, &Int(i64::from(count)), "{} bin {} count", stage, bin);
        prop_assert_eq!([numbers(TOTAL)?, numbers(SCORE)?], [Some(f64::from(total)), Some(f64::from(total + count))], "{} bin {} rollup and downstream formula", stage, bin);
        Ok(())
    })
}

fn replay(initial: impl IntoIterator<Item = Step>, steps: impl IntoIterator<Item = Step>) -> Result<(), TestCaseError> {
    let selected = Relation {
        sort: Vec::new(),
        via: vec![Link::Reverse(STOCK_BIN), Link::Match { from: SKU, to: SCAN }],
        filter: Filter::Compare { field: STATUS, comparison: Comparison::Contains, value: Text(LABELS[1].to_owned()) },
    };
    let mut model = Ledger::default();
    let mut workbook = inventory(selected.clone())?;
    initial.into_iter().try_for_each(|step| model.apply(step, &mut workbook).map(drop))?;
    compare(&workbook, &model, &selected, "initial inventory")?;
    steps.into_iter().enumerate().try_for_each(|(index, step)| {
        let stage = format!("step {index} {step:?}");
        let previous = BIN_IDS.map(|bin| model.released(&model.stocked(bin))).collect::<Vec<_>>();
        let changes = model.apply(step, &mut workbook).map_err(|error| TestCaseError::fail(format!("{stage} failed with {error}")))?;
        let affected = |field, id| changes.cells.get(&field).is_some_and(|rows| rows.contains(&id));
        BIN_IDS.zip(previous).try_for_each(|(bin, before)| {
            let after = model.released(&model.stocked(bin));
            let value = |&(_, units): &(u8, i32)| units;
            let id = record(BINS, bin);
            [
                (MATCHED, before.iter().map(value).ne(after.iter().map(value))),
                (COUNT, before.len() != after.len()),
                (TOTAL, before.iter().map(value).sum::<i32>() != after.iter().map(value).sum::<i32>()),
            ]
            .into_iter()
            .try_for_each(|(field, expected)| {
                prop_assert_eq!(affected(field, id), expected, "{} bin {} changed field {}", stage, bin, field);
                Ok::<_, TestCaseError>(())
            })
        })?;
        compare(&workbook, &model, &selected, &stage)?;
        let rebuilt = Workspace::try_from(workbook.snapshot()).map_err(|error| TestCaseError::fail(format!("{stage} restoration failed with {error}")))?;
        compare(&rebuilt, &model, &selected, &format!("{stage} after restoration"))
    })
}

#[test]
fn first_and_last_matches_recalculate_across_duplicate_paths() -> Result<(), TestCaseError> {
    replay([], [
        Step::Link(1, Some(0)),
        Step::Code(1, Some(2)),
        Step::Link(0, Some(0)),
        Step::Code(0, Some(1)),
        Step::Scan(2, Some(2)),
        Step::Units(2, Some(3)),
        Step::Membership(2, Some(2)),
        Step::Scan(0, Some(1)),
        Step::Units(0, Some(7)),
        Step::Membership(0, Some(3)),
        Step::Move(PRODUCTS, 0, 2),
        Step::Move(LINES, 0, 2),
        Step::Code(0, Some(2)),
        Step::Link(1, Some(1)),
        Step::Remove(PRODUCTS, 0),
        Step::Membership(2, Some(0)),
        Step::Membership(2, Some(2)),
        Step::Remove(LINES, 2),
    ])
}

#[property_test(config = Config::with_cases(48))]
fn sparse_edits_keep_relations_and_calculations_consistent(#[strategy = 1_u8..7] units: u8, #[strategy = vec(steps(), 1..14)] edits: Vec<Step>) -> Result<(), TestCaseError> {
    replay(
        [
            Step::Link(0, Some(0)),
            Step::Code(0, Some(0)),
            Step::Scan(0, Some(0)),
            Step::Units(0, Some(units)),
            Step::Membership(0, Some(2)),
            Step::Link(1, Some(1)),
            Step::Code(1, Some(1)),
            Step::Scan(1, Some(1)),
            Step::Units(1, Some(units + 1)),
            Step::Membership(1, Some(3)),
        ],
        edits,
    )
}

fn steps() -> impl proptest::strategy::Strategy<Value = Step> {
    let table = proptest::sample::select(vec![PRODUCTS, LINES]);
    let optional_code = || option::of(ROW_IDS);
    prop_oneof![
        (table.clone(), ROW_IDS).prop_map(|(table, row)| Step::Remove(table, row)),
        (table, ROW_IDS, 0_usize..3).prop_map(|(table, row, index)| Step::Move(table, row, index)),
        (ROW_IDS, optional_code()).prop_map(|(row, value)| Step::Code(row, value)),
        (ROW_IDS, optional_code()).prop_map(|(row, value)| Step::Scan(row, value)),
        (ROW_IDS, option::of(0_u8..8)).prop_map(|(row, value)| Step::Units(row, value)),
        (ROW_IDS, option::of(0_u8..4)).prop_map(|(row, value)| Step::Membership(row, value)),
        (ROW_IDS, option::of(BIN_IDS)).prop_map(|(row, bin)| Step::Link(row, bin)),
    ]
}
