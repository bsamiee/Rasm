use core::assert_matches;
use std::sync::Arc;

use arrow::datatypes::{DataType, Field, TimeUnit};
use arrow_schema::extension::{ExtensionType as _, Uuid};
use jiff::Timestamp;
use newtype_uuid::GenericUuid as _;
use proptest::prelude::*;
use proptest::property_test;
use rasm_arrow::{Column as _, TablesError, Units, key};
use rstest::rstest;
use uom::si::f64::{Area, Force, Length, Pressure, Ratio, ThermodynamicTemperature, Velocity};
use uuid::ContextV7;

use crate::{Failure, ItemKind, ItemUuid};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::length(Length::field("d".to_owned()), "m")]
#[case::area(Area::field("a".to_owned()), "m2")]
#[case::velocity(Velocity::field("v".to_owned()), "m s-1")]
#[case::force(Force::field("f".to_owned()), "m kg s-2")]
#[case::pressure(Pressure::field("p".to_owned()), "m-1 kg s-2")]
#[case::temperature(ThermodynamicTemperature::field("t".to_owned()), "K")]
#[case::ratio_dimensionless(Ratio::field("r".to_owned()), "1")]
fn quantity_column_field_encodes_si_dimensions_as_units_extension(#[case] field: Field, #[case] want_units: &str) {
    assert_eq!(field.data_type(), &DataType::Float64, "quantity column data type for {want_units}");
    assert!(!field.is_nullable(), "bare quantity column is non-nullable for {want_units}");
    assert_eq!(field.extension_type_name(), Some(Units::NAME), "units extension name for {want_units}");
    assert_eq!(field.extension_type_metadata(), Some(want_units), "units metadata for {want_units}");
}

#[test]
fn column_fields_encode_uuid_timestamp_option_and_vec_types() {
    let id = ItemUuid::field("id".to_owned());
    assert_eq!(id.data_type(), &DataType::FixedSizeBinary(16));
    assert!(!id.is_nullable());
    assert_eq!(id.extension_type_name(), Some(Uuid::NAME));

    let instant = Timestamp::field("at".to_owned());
    assert_eq!(instant.data_type(), &DataType::Timestamp(TimeUnit::Nanosecond, Some(Arc::from("UTC"))));
    assert!(!instant.is_nullable());

    let optional = <Option<ItemUuid>>::field("opt_id".to_owned());
    assert!(optional.is_nullable());
    assert_eq!(optional.extension_type_name(), Some(Uuid::NAME));

    let list = <Vec<Length>>::field("spans".to_owned());
    assert!(!list.is_nullable());
    assert_matches!(list.data_type(), DataType::List(item) if item.name() == Field::LIST_FIELD_DEFAULT_NAME && item.extension_type_metadata() == Some("m"));
}

#[rstest]
#[case::float64_accepted(DataType::Float64, Some("m"), true)]
#[case::float32_refused(DataType::Float32, Some("m"), false)]
#[case::int64_refused(DataType::Int64, Some("m"), false)]
#[case::missing_metadata_refused(DataType::Float64, None, false)]
fn units_extension_type_validates_data_type_and_metadata(#[case] data_type: DataType, #[case] metadata: Option<&str>, #[case] accepted: bool) {
    let built = Units::deserialize_metadata(metadata).and_then(|text| Units::try_new(&data_type, text));
    assert_eq!(built.is_ok(), accepted, "Units::try_new({data_type}, {metadata:?})");
    if let Ok(units) = built {
        assert_eq!(units.serialize_metadata().as_deref(), metadata);
    }
}

#[rstest]
#[case::unix_epoch("1970-01-01T00:00:00Z", true)]
#[case::post_epoch("2026-06-15T12:34:56.789Z", true)]
#[case::pre_epoch("1969-12-31T23:59:59Z", false)]
fn version_7_key_accepts_epoch_onward_and_refuses_pre_epoch(#[case] text: &str, #[case] accepted: bool) -> Result<(), Failure> {
    let at: Timestamp = text.parse()?;
    let context = ContextV7::new();
    let made = key::<ItemKind, _>(&context, at);
    if accepted {
        let uuid = made?;
        assert_eq!(uuid.into_untyped_uuid().get_version_num(), 7, "key at {text} is UUIDv7");
    } else {
        assert_matches!(made, Err(TablesError::Key { at: refused, .. }) if refused == at, "pre-epoch {text}");
    }
    Ok(())
}

#[property_test]
fn version_7_keys_order_strictly_with_increasing_timestamps(
    #[strategy = 0_i64..2_000_000_000_000_i64] start: i64,
    #[strategy = 1_i64..100_000_000_i64] offset: i64,
) -> Result<(), TestCaseError> {
    let first = Timestamp::from_millisecond(start).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let second = Timestamp::from_millisecond(start + offset).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let context = ContextV7::new();
    let earlier = key::<ItemKind, _>(&context, first).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let later = key::<ItemKind, _>(&context, second).map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert!(earlier.as_bytes() < later.as_bytes(), "{earlier} < {later}");
    Ok(())
}
