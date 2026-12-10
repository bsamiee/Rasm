use core::cell::OnceCell;

use calamine::{Data, Range, Reader as _};
use itertools::Itertools as _;
use rasm_bench::{assert_digest, digest_chunks, must};
use rasm_workbooks::{Value, open, recalculate, value, writing};
use rust_xlsxwriter::Workbook;
use umya_spreadsheet::CellRawValue;

use crate::regime::Regime;
use crate::workloads::{Result, Runner};

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLUMNS: u32 = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn benchmarks(profile: &mut impl Runner) {
    for (detail, rows) in [Regime::Easy, Regime::Hard].into_iter().cartesian_product([1_000_u32, 20_000]) {
        let cells = rows * COLUMNS;
        let regime = format!("{}-{cells}-cells", detail.name());
        let elements = u64::from(cells);
        let expected = digest_chunks(schedules(detail, rows).flatten().map(f64::to_le_bytes));
        let block = OnceCell::new();
        let block = || block.get_or_init(|| range(detail, rows));
        let bytes = OnceCell::new();
        let bytes = || bytes.get_or_init(|| must(write(block())));

        profile.case(
            "workbooks/read",
            &regime,
            elements,
            || (),
            |()| must(read(bytes())),
            |range| {
                let actual = must(check_range(range, rows));
                must(assert_digest(expected, actual));
                actual
            },
        );
        profile.case(
            "workbooks/stream-write",
            &regime,
            elements,
            || (),
            |()| must(write(block())),
            |written| {
                let actual = must(check_range(&must(read(written)), rows));
                must(assert_digest(expected, actual));
                actual
            },
        );

        let book = OnceCell::new();
        profile.case(
            "workbooks/recalculate",
            &regime,
            elements,
            || book.get_or_init(|| must(formulas(detail, rows))).clone(),
            |mut book| {
                let uncached = must(recalculate(&mut book, "en", "UTC"));
                assert!(uncached.is_empty(), "all dependency-ordered results must be cached");
                book
            },
            |evaluated| {
                let actual = must(check_formulas(evaluated, rows));
                must(assert_digest(expected, actual));
                actual
            },
        );
    }
}

fn schedule(row: u32) -> [f64; 10] {
    let quantity = f64::from(row.rem_euclid(97) + 1);
    let price = f64::from(row.rem_euclid(41) + 1);
    let surcharge = f64::from(row.rem_euclid(17));
    let discount = f64::from(row.rem_euclid(7));
    let cost = quantity * price;
    let extended = cost + surcharge;
    let combined = cost + extended;
    let net = combined - discount;
    [quantity, price, surcharge, discount, cost, extended, combined, net, net * 2.0, net * 3.0]
}

fn schedules(detail: Regime, rows: u32) -> impl Iterator<Item = [f64; 10]> {
    (1..=rows).scan(0.0, move |prior, row| {
        let [quantity, price, surcharge, discount, cost, extended, combined, net, doubled, tripled] = schedule(row);
        let running_total = match detail {
            Regime::Easy => tripled,
            Regime::Hard => *prior + tripled,
        };
        *prior = running_total;
        Some([quantity, price, surcharge, discount, cost, extended, combined, net, doubled, running_total])
    })
}

fn range(detail: Regime, rows: u32) -> Range<Data> {
    let mut range = Range::new((0, 0), (rows - 1, COLUMNS - 1));
    for (row, column, amount) in (0_u32..).zip(schedules(detail, rows)).flat_map(|(row, values)| (0_u32..).zip(values).map(move |(column, amount)| (row, column, amount))) {
        range.set_value((row, column), Data::Float(amount));
    }
    range
}

fn write(block: &Range<Data>) -> Result<Vec<u8>> {
    let mut book = Workbook::new();
    writing::block(book.add_worksheet_with_constant_memory()?, (0, 0), block)?;
    Ok(book.save_to_buffer()?)
}

fn read(bytes: &[u8]) -> Result<Range<Data>> {
    let mut book = open(bytes.to_vec(), None)?;
    Ok(book.worksheet_range_at(0).ok_or("schedule sheet")??)
}

fn formulas(detail: Regime, rows: u32) -> Result<umya_spreadsheet::Workbook> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    for row in 1..=rows {
        for (column, amount) in (1_u32..=4).zip(schedule(row)) {
            sheet.cell_mut((column, row)).set_value_number(amount);
        }
        let total = match (detail, row) {
            (Regime::Easy, _) | (Regime::Hard, 1) => format!("SUM(H{row}:I{row})"),
            (Regime::Hard, _) => format!("SUM(H{row}:I{row},J{})", row - 1),
        };
        let formulas = [format!("A{row}*B{row}"), format!("E{row}+C{row}"), format!("SUM(E{row}:F{row})"), format!("G{row}-D{row}"), format!("H{row}*2"), total];
        for (column, formula) in (5_u32..=COLUMNS).zip(formulas) {
            sheet.cell_mut((column, row)).set_formula(formula);
        }
    }
    Ok(book)
}

fn check_range(range: &Range<Data>, rows: u32) -> Result<u64> {
    assert_eq!(range.get_size(), (usize::try_from(rows)?, usize::try_from(COLUMNS)?), "round-tripped schedule extent");
    let decoded = (0..rows).flat_map(|row| (0..COLUMNS).map(move |column| (row, column))).map(|at| -> Result<_> {
        match value(at, range.get_value(at).ok_or("schedule cell")?)? {
            Value::Number(number) => Ok(number),
            _ => Err("schedule cell must be numeric".into()),
        }
    });
    Ok(digest_chunks(decoded.collect::<Result<Vec<_>>>()?.into_iter().map(f64::to_le_bytes)))
}

fn check_formulas(book: &umya_spreadsheet::Workbook, rows: u32) -> Result<u64> {
    let sheet = book.sheet(0)?;
    let values = (1..=rows)
        .flat_map(|row| (1..=COLUMNS).map(move |column| (column, row)))
        .map(|at| -> Result<_> {
            let cell = sheet.cell(at).ok_or("evaluated cell")?;
            match cell.raw_value() {
                CellRawValue::Numeric(amount) => Ok(*amount),
                _ => Err("expected a cached numeric cell".into()),
            }
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(digest_chunks(values.into_iter().map(f64::to_le_bytes)))
}
