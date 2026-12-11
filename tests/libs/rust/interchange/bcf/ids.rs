use std::assert_matches;

use proptest::prelude::*;
use proptest::property_test;
use rasm_bcf::{Alphabet, AspectRatio, BcfError, Constraint, FieldOfView, IfcGuid, Image, ImageFormat, Text, Uuid};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::{Failure, JPEG_1X1, PNG_1X1};

// --- [CONSTANTS] -----------------------------------------------------------------------

const IFC_ALPHABET: &str = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$";

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::nil("0000000000000000000000", 0_u128)]
#[case::max("3$$$$$$$$$$$$$$$$$$$$$", u128::MAX)]
#[case::buildingsmart_vector("2O2Fr$t4X7Zf8NOew3FLOH", 0x9808_FD7F_DC48_478E_9217_628E_833D_5611)]
#[case::single_lsb("0000000000000000000001", 1_u128)]
#[case::high_two_bits("3000000000000000000000", 3_u128 << 126)]
fn ifc_guid_matches_buildingsmart_encoding_vectors(#[case] encoded: &str, #[case] raw: u128) -> Result<(), Failure> {
    let uuid = Uuid::from_u128(raw);
    let guid = IfcGuid::from(uuid);
    assert_eq!(guid.to_string(), encoded, "encode {uuid}");
    assert_eq!(Uuid::from(encoded.parse::<IfcGuid>()?), uuid, "round-trip {encoded}");
    Ok(())
}

#[rstest]
#[case::canonical_uuid("9808fcdb-dc18-478e-a217-628ee83d5551", 0x9808_FCDB_DC18_478E_A217_628E_E83D_5551_u128)]
fn ifc_guid_accepts_hyphenated_uuid_fallback(#[case] input: &str, #[case] raw: u128) -> Result<(), Failure> {
    assert_eq!(input.parse::<IfcGuid>()?, IfcGuid::from(Uuid::from_u128(raw)), "fallback `{input}`");
    Ok(())
}

#[rstest]
#[case::overflow_leading_4("4000000000000000000000")]
fn ifc_guid_refuses_128_bit_overflow(#[case] input: &str) {
    assert_matches!(input.parse::<IfcGuid>(), Err(BcfError::Constrained(Constraint::IfcGuid(found))) if found.as_ref() == input, "`{input}`");
}

#[rstest]
#[case::exclamation("000000000000000000000!")]
#[case::space("000000000000000000000 ")]
fn ifc_guid_refuses_characters_outside_alphabet(#[case] input: &str) {
    assert_matches!(input.parse::<IfcGuid>(), Err(BcfError::Encoded { alphabet: Alphabet::IfcGuid, .. }), "`{input}`");
}

#[rstest]
#[case::empty("")]
#[case::short("000000000000000000000")]
#[case::too_long("00000000000000000000000")]
fn ifc_guid_refuses_non_uuid_lengths(#[case] input: &str) {
    assert_matches!(input.parse::<IfcGuid>(), Err(BcfError::Uuid { .. }), "`{input}`");
}

#[property_test]
fn ifc_guid_is_bijection_over_arbitrary_uuids(#[strategy = any::<[u8; 16]>()] bytes: [u8; 16]) {
    let uuid = Uuid::from_bytes(bytes);
    let guid = IfcGuid::from(uuid);
    let number = u128::from_be_bytes(bytes);
    let expected = (0..22).rev().map(|position| char::from(IFC_ALPHABET.as_bytes()[usize::from((number >> (6 * position)).to_le_bytes()[0] & 63)])).collect::<String>();
    let encoded = guid.to_string();
    prop_assert_eq!(encoded.len(), IfcGuid::LENGTH, "buildingSMART radix-64 length for {}", uuid);
    prop_assert_eq!(encoded.parse::<IfcGuid>().ok(), Some(guid), "Display -> FromStr round-trip for {}", uuid);
    prop_assert_eq!(expected.parse::<IfcGuid>().ok(), Some(guid), "buildingSMART radix-64 encoding for {}", uuid);
    prop_assert_eq!(expected.parse::<IfcGuid>().map(Uuid::from).ok(), Some(uuid), "bijection for `{}`", expected);
}

#[rstest]
#[case::trimmed("  Open  ", "Open")]
#[case::single_char("x", "x")]
fn text_sanitizes_whitespace_and_preserves_content(#[case] input: &str, #[case] want: &str) -> Result<(), Failure> {
    assert_eq!(Text::try_new(input)?.as_str(), want, "`{input}`");
    Ok(())
}

#[rstest]
#[case::empty("")]
#[case::spaces("   ")]
#[case::tabs_and_newlines("\t\r\n")]
fn text_refuses_empty_or_blank_strings(#[case] input: &str) {
    assert_matches!(Text::try_new(input), Err(BcfError::Constrained(Constraint::Text)), "`{input:?}`");
}

#[rstest]
#[case::zero(0.0)]
#[case::negative(-1.5)]
#[case::nan(f64::NAN)]
#[case::inf(f64::INFINITY)]
fn aspect_ratio_refuses_non_positive_or_non_finite(#[case] value: f64) {
    assert_matches!(AspectRatio::try_new(value), Err(BcfError::Constrained(Constraint::AspectRatio(_))), "ratio {value}");
}

#[rstest]
#[case::zero(0.0)]
#[case::negative(-45.0)]
#[case::half_turn(180.0)]
#[case::past_half_turn(210.0)]
#[case::nan(f64::NAN)]
fn field_of_view_refuses_values_outside_open_half_turn(#[case] degrees: f64) {
    assert_matches!(FieldOfView::try_new(Angle::new::<degree>(degrees)), Err(BcfError::Constrained(Constraint::FieldOfView(_))), "fov {degrees}");
}

#[rstest]
#[case::png(PNG_1X1, ImageFormat::Png)]
#[case::jpeg(JPEG_1X1, ImageFormat::Jpg)]
fn image_classifies_png_and_jpeg_signatures(#[case] bytes: &[u8], #[case] want: ImageFormat) -> Result<(), Failure> {
    let image = Image::try_from(bytes.to_vec().into_boxed_slice()).map_err(|_| Failure::Image)?;
    assert_eq!(*AsRef::<ImageFormat>::as_ref(&image), want);
    assert_eq!(AsRef::<[u8]>::as_ref(&image), bytes);
    Ok(())
}

#[rstest]
#[case::empty(&[])]
#[case::plain_text(b"not an image")]
#[case::gif(b"GIF89a\x01\x00\x01\x00\x00\x00\x00;")]
fn image_refuses_unsupported_or_corrupt_bytes(#[case] bytes: &[u8]) {
    assert_eq!(Image::try_from(bytes.to_vec().into_boxed_slice()), Err(bytes.to_vec().into_boxed_slice()));
}
