use formualizer_common::LiteralValue;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_workbooks::{Field, FieldId, FieldKind, RecordId, Workspace};
use uuid::Uuid;

use super::Ledger;

// --- [FIXTURE] -------------------------------------------------------------------------

fn accounts(width: u32) -> (Ledger, Workspace, FieldId, RecordId) {
    let mut ledger = Ledger::new((32, Some(16)));
    let workspace = &mut ledger.workspace;
    let entry = must(workspace.record(Ledger::FIRST));
    let sheet = entry.sheet;
    let book = must(workspace.owner(sheet));
    let field = *must(entry.links.keys().next().ok_or("account link"));
    let accounts = must(workspace.record(Ledger::PARENT)).sheet;
    let target = must(must(workspace.rows(accounts)).nth(1).ok_or("second account"));
    must(workspace.revise(|snapshot| {
        let fields = &mut snapshot.books[&book].sheets[&sheet].fields;
        let columns = (must(u32::try_from(fields.len()))..width).map(|column| FieldId(Uuid::from_u128(u128::from(column) << 64)));
        fields.extend(columns.clone().map(|id| (id, Field { required: true, ..Field::new(id.to_string(), FieldKind::Text) })));
        snapshot.records.iter_mut().filter(|(_, record)| record.sheet == sheet).for_each(|(id, record)| {
            record.values.extend(columns.clone().map(|column| (column, LiteralValue::Text(format!("{id}/{column}")))));
        });
    }));
    let previous = workspace.clone();
    (ledger, previous, field, target)
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::mutating(
        [8, 32, 128, 512],
        |width| Id::new("workbook-edit", "wide", Size::new(u64::from(width), "fields")),
        accounts,
        |(ledger, _, field, target)| ledger.workspace.edit(|edit| edit.set_links(Ledger::FIRST, *field, [*target])),
        |(ledger, previous, field, target), result| {
            let changed = result.as_ref().or_refuse("reassign entry")?;
            let entries = changed.cells.get(field).or_refuse("entry changes")?;
            let accounts = changed.cells.get(&Ledger::TOTAL).or_refuse("balance changes")?;
            Refused::equal(changed.cells.len(), 2, "only the link and balance fields change")?;
            Refused::unless(entries.len() == 1 && entries.contains(&Ledger::FIRST), "one reassigned entry")?;
            Refused::unless(accounts.len() == 2 && accounts.contains(&Ledger::PARENT) && accounts.contains(target), "the two affected accounts")?;
            let entry = ledger.workspace.record(Ledger::FIRST).or_refuse("edited entry")?;
            let original = previous.record(Ledger::FIRST).or_refuse("retained entry")?;
            Refused::unless(entry.values == original.values, "all scalar values survive reassignment")?;
            Refused::unless(entry.links.get(field).or_refuse("current link")? == &[*target], "assigned account")?;
            Refused::unless(original.links.get(field).or_refuse("previous link")? == &[Ledger::PARENT], "previous assignment survives in the retained revision")?;
            let balance = |id| ledger.workspace.value(id, Ledger::TOTAL).or_refuse("account balance")?.as_serial_number().or_refuse("numeric balance");
            let debit = balance(Ledger::PARENT)?;
            let credit = balance(*target)?;
            Refused::equal(debit, f64::from((ledger.group_size - 1) * Ledger::INITIAL), "previous account loses one entry")?;
            Refused::equal(credit, f64::from((ledger.group_size + 1) * Ledger::INITIAL), "next account gains one entry")?;
            let columns = u64::try_from(entry.values.len()).or_refuse("entry width")?;
            Ok(digest([debit.to_le_bytes(), credit.to_le_bytes(), columns.to_le_bytes()]))
        },
    )
}
