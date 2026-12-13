#![feature(default_field_values, deref_patterns, iterator_try_collect)]

use core::num::TryFromIntError;
use core::str::Utf8Error;
use std::io;
use std::sync::{Arc, LazyLock};

use color::OpaqueColor;
use fontdb::Database;
use krilla::metadata::Metadata;
use kurbo::{Line, Point, Rect, Shape as _, Size};
use linesweeper::FillRule;
use moxcms::{ColorProfile, DataColorSpace, LutDataType, LutStore, LutType, LutWarehouse, Matrix3d, ProfileClass, ProfileText, RenderingIntent, Xyzd};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::{Color, DashesError, Element, LineworkError, Path, Pen, PositiveLength, PositiveLengthError, Region, ResolutionError};
use rasm_pdf::{Options, OutputIntent, PdfError};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use typed_floats::{InvalidNumber, as_const};
use uom::si::f64::Length;
use uom::si::length::point_computer;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    NonemptyPages,
    Page,
    FirstPage,
    TwoReorderedPages,
    IndirectStructureRoot,
    OneRetainedField,
    TwoPages,
    TwoRearrangedPages,
    LibertinusSerif,
    Glyph,
    GlyphAdvance,
    Opacity,
    CmykFillOperator,
    FillOpacity,
    DashOperator,
    SpotColorSpace,
    SpotTint,
    UriLink,
    PageLink,
    FileSpecification,
    UnshapedTextRefusal,
    OneImageOnScannedPage,
    SampleDepth,
    TaggingValidation,
    XmpProperty,
    AccessibleFigureTag,
    PdfXOutputIntent,
    PdfXIdentificationExtensionSchema,
    ConvertedPage,
    UnsupportedIdentificationRefusals,
    ValidTsaCmsSignature,
    FlattenedPage,
    OneSignature,
    FourByteRangeValues,
    SignatureContents,
    SecondSignatureContents,
    TimestampedSignature,
    TimestampedCmsContents,
    CmsSigner,
    SignatureTimeStampAttribute,
    TimestampInformation,
    RedactedPage,
    OneExtractedPage,
    RedRectangleFollowedByBlueStroke,
    SrgbStroke,
    PathElement,
    OneFilledPathPerLayer,
    WallsAndGuides,
    ExtractedPage,
    OneViewport,
    SheetOneDestination,
    EncryptionState,
    OptionalContentGroup,
    InvalidPageRefusals,
    Tile,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.05);

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Pdf(#[from] PdfError),
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Length(#[from] PositiveLengthError),
    #[error(transparent)]
    Dashes(#[from] DashesError),
    #[error(transparent)]
    Resolution(#[from] ResolutionError),
    #[error(transparent)]
    Font(#[from] skrifa::raw::ReadError),
    #[error(transparent)]
    Int(#[from] TryFromIntError),
    #[error(transparent)]
    Utf8(#[from] Utf8Error),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Jiff(#[from] jiff::Error),
    #[error(transparent)]
    Lopdf(#[from] lopdf::Error),
    #[error(transparent)]
    Oxide(#[from] pdf_oxide::Error),
    #[error(transparent)]
    Xml(#[from] roxmltree::Error),
    #[error(transparent)]
    Cms(#[from] moxcms::CmsError),
    #[error(transparent)]
    Tiff(#[from] tiff::TiffError),
    #[error(transparent)]
    Rcgen(#[from] rcgen::Error),
    #[error(transparent)]
    RasnEncode(#[from] rasn::error::EncodeError),
    #[error(transparent)]
    RasnDecode(#[from] rasn::error::DecodeError),
    #[error(transparent)]
    Url(#[from] reqwest::Error),
    #[error(transparent)]
    ParseUrl(<reqwest::Url as core::str::FromStr>::Err),
    #[error(transparent)]
    Join(#[from] tokio::task::JoinError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn point_unit() -> Result<PositiveLength, Failure> { Ok(PositiveLength::try_new(Length::new::<point_computer>(1.0))?) }

fn base_options() -> Result<Options, Failure> {
    static FONT_DB: LazyLock<Arc<Database>> = LazyLock::new(|| {
        let mut database = Database::new();
        typst_kit::fonts::embedded().for_each(|(font, _)| database.load_font_data(font.data().as_slice().to_vec()));
        Arc::new(database)
    });
    Ok(Options {
        application: Arc::from("rasm-test"),
        metadata: Metadata::new().title("Test Document".to_owned()),
        created: "2026-06-15T12:00:00Z[UTC]".parse()?,
        fonts: Arc::clone(&FONT_DB),
        tolerance: TOLERANCE,
        ..
    })
}

fn rect_fill(rect: Rect, rgb: [f32; 3]) -> Result<Element, Failure> {
    let region = Region::new(rect, FillRule::NonZero, TOLERANCE)?;
    Ok(Element::Fill { region, color: Color::Srgb(OpaqueColor::new(rgb)), .. })
}

fn line_stroke(from: Point, to: Point, width: f64, rgb: [f32; 3]) -> Result<Element, Failure> {
    let path = Path::try_new(Line::new(from, to).to_path(0.01)).map_err(LineworkError::from)?;
    let pen = Pen { width: PositiveFinite::new(width)?, color: Color::Srgb(OpaqueColor::new(rgb)), .. };
    Ok(Element::Stroke { path, pen, linetype: None })
}

fn simple_page(size: Size, layers: Vec<Layer>) -> Result<Page, Failure> { Ok(Page { size, unit: point_unit()?, layers, .. }) }

fn cmyk_intent() -> Result<OutputIntent, Failure> {
    let a2b_clut = (0..16_u16)
        .flat_map(|corner| {
            let [cyan, magenta, yellow, black] = [8, 4, 2, 1].map(|mask| corner & mask != 0);
            [(!cyan && !black, 31_595), (!magenta && !black, 32_768), (!yellow && !black, 27_027)].map(|(on, value)| u16::from(on) * value)
        })
        .collect();
    let b2a_clut = (0..8_u16)
        .flat_map(|corner| {
            let [cyan, magenta, yellow] = [4, 2, 1].map(|mask| corner & mask == 0);
            let black = cyan && magenta && yellow;
            [cyan && !black, magenta && !black, yellow && !black, black].map(|on| u16::from(on) * u16::MAX)
        })
        .collect();
    let lut = |inputs, outputs, clut| {
        LutWarehouse::Lut(LutDataType {
            num_input_channels: inputs,
            num_output_channels: outputs,
            num_clut_grid_points: 2,
            matrix: Matrix3d::IDENTITY,
            num_input_table_entries: 2,
            num_output_table_entries: 2,
            input_table: LutStore::Store16([0, u16::MAX].repeat(usize::from(inputs))),
            clut_table: LutStore::Store16(clut),
            output_table: LutStore::Store16([0, u16::MAX].repeat(usize::from(outputs))),
            lut_type: LutType::Lut16,
        })
    };
    let [a2b, b2a] = [lut(4, 3, a2b_clut), lut(3, 4, b2a_clut)];
    let mut profile = ColorProfile::default();
    profile.pcs = DataColorSpace::Xyz;
    profile.color_space = DataColorSpace::Cmyk;
    profile.profile_class = ProfileClass::OutputDevice;
    profile.rendering_intent = RenderingIntent::RelativeColorimetric;
    profile.white_point = Xyzd::new(0.9642, 1.0, 0.8249);
    profile.media_white_point = Some(profile.white_point);
    profile.lut_a_to_b_perceptual = Some(a2b.clone());
    profile.lut_a_to_b_colorimetric = Some(a2b);
    profile.lut_b_to_a_perceptual = Some(b2a.clone());
    profile.lut_b_to_a_colorimetric = Some(b2a);
    profile.description = Some(ProfileText::PlainString("Rasm Test CMYK".to_owned()));
    profile.copyright = Some(ProfileText::PlainString("Test".to_owned()));
    Ok(OutputIntent::new(Arc::from(profile.encode()?))?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod assembly;
mod authoring;
mod conformance;
mod editing;
mod extraction;
mod layers;
mod measurement;
mod navigation;
mod persistence;
mod proofs;
