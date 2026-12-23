use core::assert_matches;

use proptest::{prop_assert_eq, property_test};
use rasm_bcf::visualization::{FieldOfView, Image, ImageFormat};
use rasm_bcf::{Alphabet, BcfError, Constraint, IfcGuid, Text};
use rasm_testing::fixtures::PNG_1X1;
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::Angle;
use uuid::Uuid;

use crate::errors::Failure;
use crate::fixtures::JPEG_1X1;

// --- [FIXTURES] ------------------------------------------------------------------------

const IFC_ALPHABET: &str = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$";

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ENCODINGS]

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

#[property_test]
fn ifc_guid_is_bijection_over_arbitrary_uuids(bytes: [u8; 16]) {
    let uuid = Uuid::from_bytes(bytes);
    let guid = IfcGuid::from(uuid);
    let number = u128::from_be_bytes(bytes);
    let expected = (0..u128::BITS.div_ceil(6)).rev().map(|position| char::from(IFC_ALPHABET.as_bytes()[usize::from((number >> (6 * position)).to_le_bytes()[0] & 63)])).collect::<String>();
    let encoded = guid.to_string();
    let decoded = encoded.parse::<IfcGuid>()?;
    assert_eq!(encoded, expected, "buildingSMART radix-64 encoding for {uuid}");
    prop_assert_eq!(decoded, guid, "Display -> FromStr round-trip for {}", uuid);
    prop_assert_eq!(Uuid::from(decoded), uuid, "bijection for `{}`", expected);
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

#[rstest]
#[case::png(PNG_1X1, ImageFormat::Png)]
#[case::jpeg(JPEG_1X1, ImageFormat::Jpg)]
fn image_classifies_png_and_jpeg_signatures(#[case] bytes: &[u8], #[case] want: ImageFormat) -> Result<(), Failure> {
    let image = Image::try_from(Box::<[u8]>::from(bytes))?;
    assert_eq!(image.format, want);
    assert_eq!(&*image.content, bytes);
    Ok(())
}

#[rstest]
#[case::empty(&[])]
#[case::plain_text(b"not an image")]
#[case::gif(b"GIF89a\x01\x00\x01\x00\x00\x00\x00;")]
fn image_refuses_unsupported_or_corrupt_bytes(#[case] bytes: &[u8]) {
    assert_eq!(Image::try_from(Box::<[u8]>::from(bytes)), Err(bytes.into()));
}

// --- [CONSTRAINTS]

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
