use core::assert_matches;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::thread;

use chrono::{DateTime, FixedOffset};
use formualizer_common::{DateSystem, ExcelError, ExcelErrorKind, LiteralValue, date_to_serial_for};
use formualizer_eval::function::Function;
use formualizer_eval::function_registry::try_register_function;
use formualizer_eval::traits::{ArgumentHandle, CalcValue, FunctionContext};
use rasm_workbooks::FieldId;
use rasm_workbooks::formulas::{Evaluation, Formula, FormulaError};
use rstest::rstest;
use uuid::Uuid;

use crate::errors::Failure;
use crate::fixtures::{roundtrip, text};

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn formula_compiles_once_and_evaluates_each_record_with_stable_field_ids() -> Result<(), Failure> {
    let [quantity, price, status, unused] = [10, 11, 12, 13].map(Uuid::from_u128).map(FieldId);
    let formula = Formula::new("=IF(STATE=\"cancelled\",0,QUANTITY*UNIT_PRICE+Qty)", [("quantity", quantity), ("unit_price", price), ("state", status), ("qty", quantity), ("notes", unused)]);

    let restored = roundtrip(&formula)?;
    assert_eq!(restored, formula);
    let compiled = restored.compile()?;
    assert_eq!(compiled.dependencies().collect::<Vec<_>>(), [quantity, price, status]);
    assert!(!compiled.is_volatile());

    let evaluate = |(state, count, rate, expected): (&str, f64, f64, f64)| {
        let mut read_order = Vec::new();
        let values = BTreeMap::from([(price, LiteralValue::Number(rate)), (quantity, LiteralValue::Number(count)), (status, text(state))]);
        let observed = compiled.evaluate(|field| {
            read_order.push(field);
            values.get(&field).cloned().unwrap_or(LiteralValue::Empty)
        });
        assert_eq!(observed.as_serial_number(), Some(expected));
        assert_eq!(read_order, [quantity, price, status]);
    };
    thread::scope(|scope| {
        [("quoted", 5.0, 19.0, 100.0), ("reserved", 8.0, 4.5, 44.0), ("cancelled", 19.0, 4.5, 0.0)].into_iter().for_each(|case| {
            scope.spawn(move || evaluate(case));
        });
    });
    Ok(())
}

#[test]
fn formula_uses_native_let_and_lambda_scopes_with_sibling_initializers() -> Result<(), FormulaError> {
    let [free, shadowed] = [42, 43].map(Uuid::from_u128).map(FieldId);
    let compiled = Formula::new("=LET(partial,rate+2,rate,partial*3,LAMBDA(input,input+rate)(4))", [("rate", free), ("partial", shadowed), ("input", shadowed)]).compile()?;

    assert_eq!(compiled.dependencies().collect::<Vec<_>>(), [free]);
    assert_eq!(compiled.evaluate(|_| LiteralValue::Int(7)).as_serial_number(), Some(31.0));
    Ok(())
}

#[test]
fn formula_aggregates_linked_arrays_and_preserves_formula_errors() -> Result<(), FormulaError> {
    let charges = FieldId(Uuid::from_u128(5));
    let compiled = Formula::new("=IF(COUNT(CHARGES)>0,AVERAGE(charges),NA())", [("charges", charges)]).compile()?;
    let total = compiled.evaluate(|_| LiteralValue::Array(vec![vec![LiteralValue::Int(10)], vec![LiteralValue::Number(12.5)], vec![LiteralValue::Empty]]));
    assert_eq!(total.as_serial_number(), Some(11.25));
    let absent = compiled.evaluate(|_| LiteralValue::Array(Vec::new()));
    assert_matches!(absent, LiteralValue::Error(error) if error.kind == ExcelErrorKind::Na);
    Ok(())
}

#[test]
fn formula_maps_a_linked_list_and_returns_its_array_shape() -> Result<(), FormulaError> {
    let entries = FieldId(Uuid::from_u128(6));
    let compiled = Formula::new("=_xlfn.MAP(entries,_xlfn.LAMBDA(amount,ABS(amount)*2))", [("entries", entries)]).compile()?;

    let observed = compiled.evaluate(|_| LiteralValue::Array(vec![vec![LiteralValue::Int(-5)], vec![LiteralValue::Number(1.25)]]));
    assert_matches!(&observed, LiteralValue::Array(deref!([deref!([first]), deref!([second])]))
        if (first.as_serial_number(), second.as_serial_number()) == (Some(10.0), Some(2.5)));
    Ok(())
}

#[test]
fn compiled_formula_keeps_its_function_when_an_application_replaces_a_registration() -> Result<(), FormulaError> {
    struct Multiplier(i64);

    impl Function for Multiplier {
        fn name(&self) -> &'static str { "RECORD_TEST_MULTIPLIER" }

        fn eval<'context>(&self, _args: &[ArgumentHandle<'_, 'context>], _ctx: &dyn FunctionContext<'context>) -> Result<CalcValue<'context>, ExcelError> {
            Ok(CalcValue::Scalar(LiteralValue::Int(self.0)))
        }
    }

    let prior = Multiplier(3);
    let formula = Formula::new(&format!("={}()", prior.name()), []);
    assert_matches!(try_register_function(Arc::new(prior)), Ok(()));
    let compiled = formula.compile()?;
    assert_matches!(try_register_function(Arc::new(Multiplier(7))), Ok(()));
    let read = |_| LiteralValue::Empty;
    assert_eq!(compiled.evaluate(read), LiteralValue::Int(3));
    assert_eq!(formula.compile()?.evaluate(read), LiteralValue::Int(7));
    Ok(())
}

#[rstest]
#[case::relative_coordinate("=A1+1", "A1")]
#[case::absolute_sheet_coordinate("='Other Sheet'!$B$1", "'Other Sheet'!$B$1")]
#[case::inside_unreached_branch("=IF(FALSE,A1,17)", "A1")]
fn formula_rejects_positional_references_during_compilation(#[case] expression: &str, #[case] expected: &str) {
    let formula = Formula::new(expression, []);
    assert_matches!(formula.compile(), Err(FormulaError::Input { name: reference, reason: rasm_workbooks::formulas::ReferenceError::Reference }) if reference == expected);
}

#[test]
fn formula_diagnostics_distinguish_parser_errors_and_unbound_or_ambiguous_names() {
    let cost = ("cost", FieldId(Uuid::from_u128(50)));
    let missing = Formula::new("=COST+tax", [cost]);
    assert_matches!(missing.compile(), Err(FormulaError::Input { name, reason: rasm_workbooks::formulas::ReferenceError::Unbound }) if name == "tax");
    let syntax = Formula::new("=cost+", [cost]);
    assert_matches!(syntax.compile(), Err(FormulaError::Parse(diagnostic)) if diagnostic.position.is_some());
    let duplicate = Formula::new("=CoSt", [cost, ("COST", FieldId(Uuid::from_u128(51)))]);
    assert_matches!(duplicate.compile(), Err(FormulaError::Input { name, reason: rasm_workbooks::formulas::ReferenceError::Duplicate }) if name.eq_ignore_ascii_case("cost"));
}

#[test]
fn volatile_formulas_reproduce_with_supplied_clock_seed_and_epoch() -> Result<(), Failure> {
    let instant = DateTime::UNIX_EPOCH.with_timezone(&FixedOffset::east_opt(7_200).ok_or(Failure::Missing(core::panic::Location::caller()))?);
    let runtime = Evaluation { instant, seed: 42, epoch: 8, date_system: DateSystem::Excel1904 };
    let compiled = Formula::new("=TODAY()+RAND()", []).compile()?;
    assert!(compiled.is_volatile());
    let read = |_| LiteralValue::Empty;
    let first = compiled.evaluate_with(&runtime, read).as_serial_number();
    assert_eq!(first, compiled.evaluate_with(&runtime, read).as_serial_number());
    let other_epoch = compiled.evaluate_with(&Evaluation { epoch: 9, ..runtime }, read).as_serial_number();
    assert_ne!(first, other_epoch);
    let serial = date_to_serial_for(runtime.date_system, &DateTime::UNIX_EPOCH.date_naive());
    assert!(first.is_some_and(|day| (serial..serial + 1.0).contains(&day)));

    let current = Formula::new("=NOW()", []).compile()?;
    let expected = date_to_serial_for(DateSystem::Excel1900, &DateTime::UNIX_EPOCH.date_naive());
    assert_eq!(current.evaluate(read).as_serial_number(), Some(expected));
    assert_eq!(current.evaluate_with(&runtime, read).as_serial_number(), Some(serial + 2.0 / 24.0));
    Ok(())
}
