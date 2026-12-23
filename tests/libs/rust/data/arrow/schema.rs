use core::assert_matches;

use arrow::datatypes::{DataType, Field, TimeUnit};
use arrow::error::ArrowError;
use arrow_schema::extension::{ExtensionType as _, Uuid};
use jiff::Timestamp;
use newtype_uuid::GenericUuid as _;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_arrow::RecordError;
use rasm_arrow::columns::{Column as _, Key, Units};
use rstest::rstest;
use uom::si::f64::{AmountOfSubstance, Area, ElectricCurrent, Force, Length, LuminousIntensity, Pressure, Ratio, ThermodynamicTemperature, Velocity};
use uuid::ContextV7;

use crate::errors::Failure;
use crate::fixtures::{ItemKind, ItemUuid};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [COLUMNS]

#[rstest]
#[case::uuid(ItemUuid::field("id"), Field::new("id", DataType::FixedSizeBinary(16), false).with_extension_type(Uuid))]
#[case::timestamp(Timestamp::field("at"), Field::new("at", DataType::Timestamp(TimeUnit::Nanosecond, Some("UTC".into())), false))]
#[case::optional_uuid(<Option<ItemUuid>>::field("opt_id"), Field::new("opt_id", DataType::FixedSizeBinary(16), true).with_extension_type(Uuid))]
#[case::optional_list(<Option<Vec<Option<ItemUuid>>>>::field("ids"), Field::new_list("ids", Field::new("item", DataType::FixedSizeBinary(16), true).with_extension_type(Uuid), true))]
fn columns_preserve_name_storage_type_extension_and_nullability(#[case] found: Field, #[case] want: Field) {
    assert_eq!(found, want);
}

#[test]
fn nested_required_lists_keep_both_levels_non_nullable() {
    let inner = Field::new("item", DataType::Timestamp(TimeUnit::Nanosecond, Some("UTC".into())), false);
    assert_eq!(<Vec<Vec<Timestamp>>>::field("times"), Field::new_list("times", Field::new_list("item", inner, false), false));
}

// --- [UNITS]

#[rstest]
#[case::length(Length::field("d"), "m")]
#[case::area(Area::field("a"), "m2")]
#[case::velocity(Velocity::field("v"), "m s-1")]
#[case::force(Force::field("f"), "m kg s-2")]
#[case::pressure(Pressure::field("p"), "m-1 kg s-2")]
#[case::temperature(ThermodynamicTemperature::field("t"), "K")]
#[case::electric_current(ElectricCurrent::field("i"), "A")]
#[case::amount(AmountOfSubstance::field("n"), "mol")]
#[case::luminous_intensity(LuminousIntensity::field("j"), "cd")]
#[case::ratio_dimensionless(Ratio::field("r"), "1")]
fn quantity_column_field_encodes_si_dimensions_as_units_extension(#[case] field: Field, #[case] want_units: &str) -> Result<(), ArrowError> {
    assert_eq!(field.data_type(), &DataType::Float64, "quantity column data type for {want_units}");
    assert!(!field.is_nullable(), "bare quantity column is non-nullable for {want_units}");
    assert_eq!(field.extension_type_name(), Some("rasm.units"), "units extension name for {want_units}");
    assert_eq!(field.try_extension_type::<Units>()?.metadata(), want_units);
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

// --- [KEYS]

#[rstest]
#[case::unix_epoch(0, 0)]
#[case::submillisecond(999_999, 0)]
#[case::millisecond(1_000_000, 1)]
fn version_7_key_encodes_whole_milliseconds(#[case] nanos: i128, #[case] millis: u32) -> Result<(), Failure> {
    let uuid = Key::at::<ItemKind, _>(&ContextV7::new(), Timestamp::from_nanosecond(nanos)?)?.into_untyped_uuid();
    assert_eq!(
        (uuid.get_timestamp().map(|timestamp| timestamp.to_unix()), uuid.get_version(), uuid.get_variant()),
        (Some((0, millis * 1_000_000)), Some(uuid::Version::SortRand), uuid::Variant::RFC4122),
    );
    Ok(())
}

#[test]
fn version_7_key_refuses_the_nanosecond_before_the_epoch() -> Result<(), Failure> {
    let at = Timestamp::from_nanosecond(-1)?;
    assert_matches!(Key::at::<ItemKind, _>(&ContextV7::new(), at), Err(RecordError::Key { at: refused, .. }) if refused == at);
    Ok(())
}

#[property_test]
fn version_7_keys_order_strictly_with_increasing_timestamps(
    #[strategy = 0_i64..2_000_000_000_000_i64] start: i64,
    #[strategy = 1_i64..100_000_000_i64] offset: i64,
) -> proptest::test_runner::TestCaseResult {
    let millis = [start, start + offset];
    let context = ContextV7::new();
    let keys = millis.try_map(Timestamp::from_millisecond)?.try_map(|at| Key::at::<ItemKind, _>(&context, at))?;
    let encoded = millis.map(i64::to_be_bytes);
    prop_assert_eq!(keys.each_ref().map(|key| &key.as_bytes()[..6]), encoded.each_ref().map(|bytes| &bytes[2..]), "timestamps: {:?}", millis);
    let [earlier, later] = keys;
    prop_assert!(earlier.as_bytes() < later.as_bytes(), "{earlier} < {later}");
    Ok(())
}
