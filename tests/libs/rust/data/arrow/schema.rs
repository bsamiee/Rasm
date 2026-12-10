use core::assert_matches;
use std::sync::Arc;

use arrow::datatypes::{DataType, Field, TimeUnit};
use arrow::error::ArrowError;
use arrow_schema::extension::{ExtensionType as _, Uuid};
use jiff::Timestamp;
use newtype_uuid::GenericUuid as _;
use proptest::prelude::*;
use proptest::property_test;
use rasm_arrow::{Column as _, TablesError, Units, key};
use rstest::rstest;
use uom::si::f64::{AmountOfSubstance, Area, ElectricCurrent, Force, Length, LuminousIntensity, Pressure, Ratio, ThermodynamicTemperature, Velocity};
use uuid::ContextV7;

use crate::fixtures::{Failure, ItemKind, ItemUuid};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::length(Length::field("d".to_owned()), "m")]
#[case::area(Area::field("a".to_owned()), "m2")]
#[case::velocity(Velocity::field("v".to_owned()), "m s-1")]
#[case::force(Force::field("f".to_owned()), "m kg s-2")]
#[case::pressure(Pressure::field("p".to_owned()), "m-1 kg s-2")]
#[case::temperature(ThermodynamicTemperature::field("t".to_owned()), "K")]
#[case::electric_current(ElectricCurrent::field("i".to_owned()), "A")]
#[case::amount(AmountOfSubstance::field("n".to_owned()), "mol")]
#[case::luminous_intensity(LuminousIntensity::field("j".to_owned()), "cd")]
#[case::ratio_dimensionless(Ratio::field("r".to_owned()), "1")]
fn quantity_column_field_encodes_si_dimensions_as_units_extension(#[case] field: Field, #[case] want_units: &str) {
    assert_eq!(field.data_type(), &DataType::Float64, "quantity column data type for {want_units}");
    assert!(!field.is_nullable(), "bare quantity column is non-nullable for {want_units}");
    assert_eq!(field.extension_type_name(), Some("rasm.units"), "units extension name for {want_units}");
    assert_eq!(field.extension_type_metadata(), Some(want_units), "units metadata for {want_units}");
}

#[rstest]
#[case::uuid(ItemUuid::field("id".to_owned()), Field::new("id", DataType::FixedSizeBinary(16), false).with_extension_type(Uuid))]
#[case::timestamp(Timestamp::field("at".to_owned()), Field::new("at", DataType::Timestamp(TimeUnit::Nanosecond, Some(Arc::from("UTC"))), false))]
#[case::optional_uuid(<Option<ItemUuid>>::field("opt_id".to_owned()), Field::new("opt_id", DataType::FixedSizeBinary(16), true).with_extension_type(Uuid))]
#[case::optional_list(<Option<Vec<Option<ItemUuid>>>>::field("ids".to_owned()), Field::new_list("ids", Field::new("item", DataType::FixedSizeBinary(16), true).with_extension_type(Uuid), true))]
fn columns_preserve_name_storage_type_extension_and_nullability(#[case] found: Field, #[case] want: Field) {
    assert_eq!(found, want);
}

#[test]
fn nested_required_lists_keep_both_levels_non_nullable() {
    let inner = Field::new("item", DataType::Timestamp(TimeUnit::Nanosecond, Some(Arc::from("UTC"))), false);
    assert_eq!(<Vec<Vec<Timestamp>>>::field("times".to_owned()), Field::new_list("times", Field::new_list("item", inner, false), false));
}

#[test]
fn units_extension_round_trips_metadata() -> Result<(), Failure> {
    let units = Units::try_new(&DataType::Float64, Units::deserialize_metadata(Some("kg m2 s-3"))?)?;
    assert_eq!((units.metadata().as_str(), units.serialize_metadata().as_deref()), ("kg m2 s-3", Some("kg m2 s-3")));
    Ok(())
}

#[rstest]
#[case::float32(DataType::Float32)]
#[case::int64(DataType::Int64)]
fn units_extension_rejects_storage_other_than_float64(#[case] data_type: DataType) {
    assert_matches!(Units::try_new(&data_type, "m".to_owned()), Err(ArrowError::InvalidArgumentError(_)));
}

#[test]
fn units_extension_requires_metadata() {
    assert_matches!(Units::deserialize_metadata(None), Err(ArrowError::InvalidArgumentError(_)));
}

#[rstest]
#[case::unix_epoch("1970-01-01T00:00:00Z", [0, 0, 0, 0, 0, 0])]
#[case::millisecond("1970-01-01T00:00:00.001Z", [0, 0, 0, 0, 0, 1])]
fn version_7_key_encodes_rfc_9562_timestamp_and_version(#[case] text: &str, #[case] milliseconds: [u8; 6]) -> Result<(), Failure> {
    let uuid = key::<ItemKind, _>(&ContextV7::new(), text.parse()?)?.into_untyped_uuid();
    assert_eq!((&uuid.as_bytes()[..6], uuid.get_version_num(), uuid.get_variant()), (milliseconds.as_slice(), 7, uuid::Variant::RFC4122), "{text}");
    Ok(())
}

#[rstest]
#[case::one_nanosecond("1969-12-31T23:59:59.999999999Z")]
fn version_7_key_refuses_pre_epoch_timestamp(#[case] text: &str) -> Result<(), Failure> {
    let at = text.parse()?;
    assert_matches!(key::<ItemKind, _>(&ContextV7::new(), at), Err(TablesError::Key { at: refused, .. }) if refused == at);
    Ok(())
}

#[property_test]
fn version_7_keys_order_strictly_with_increasing_timestamps(#[strategy = 0_i64..2_000_000_000_000_i64] start: i64, #[strategy = 1_i64..100_000_000_i64] offset: i64) -> Result<(), TestCaseError> {
    let first = Timestamp::from_millisecond(start).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let second = Timestamp::from_millisecond(start + offset).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let context = ContextV7::new();
    let earlier = key::<ItemKind, _>(&context, first).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let later = key::<ItemKind, _>(&context, second).map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(&earlier.as_bytes()[..6], &start.to_be_bytes()[2..], "timestamp: {}", start);
    prop_assert_eq!(&later.as_bytes()[..6], &(start + offset).to_be_bytes()[2..], "timestamp: {}", start + offset);
    prop_assert!(earlier.as_bytes() < later.as_bytes(), "{earlier} < {later}");
    Ok(())
}
