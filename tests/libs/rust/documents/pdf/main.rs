#![feature(default_field_values)]

use std::io;
use std::sync::{Arc, LazyLock};

use color::OpaqueColor;
use fontdb::Database;
use jiff::ZonedDateTime;
use krilla::metadata::Metadata;
use kurbo::{Line, Point, Rect, Shape as _, Size};
use linesweeper::FillRule;
use moxcms::{ColorProfile, DataColorSpace, LutDataType, LutStore, LutType, LutWarehouse, Matrix3d, ProfileClass, ProfileText, RenderingIntent, Xyzd};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::{Color, Element, LineworkError, Path, Pen, PositiveLength, Region, Width};
use rasm_pdf::{Options, OutputIntent, PdfError};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::Length;
use uom::si::length::point_computer;

// --- [CONSTANTS] -----------------------------------------------------------------------

static FONT_DB: LazyLock<Arc<Database>> = LazyLock::new(|| {
    let mut database = Database::new();
    for (font, _) in typst_kit::fonts::embedded() {
        database.load_font_data(font.data().as_slice().to_vec());
    }
    Arc::new(database)
});

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Pdf(#[from] PdfError),
    #[error(transparent)]
    Linework(#[from] LineworkError),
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
    #[error("missing expected {0}")]
    Missing(&'static str),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn fonts() -> Arc<Database> { Arc::clone(&FONT_DB) }

fn tolerance() -> Result<StrictlyPositiveFinite, Failure> { StrictlyPositiveFinite::new(0.05).map_err(|_| Failure::Missing("tolerance")) }

fn point_unit() -> Result<PositiveLength, Failure> { PositiveLength::try_new(Length::new::<point_computer>(1.0)).map_err(|_| Failure::Missing("point unit")) }

fn fixed_created() -> Result<ZonedDateTime, Failure> { Ok("2026-06-15T12:00:00Z[UTC]".parse()?) }

fn base_options() -> Result<Options, Failure> {
    Ok(Options { application: Arc::from("rasm-test"), metadata: Metadata::new().title("Test Document".to_owned()), created: fixed_created()?, fonts: fonts(), tolerance: tolerance()?, .. })
}

fn rect_fill(rect: Rect, rgb: [f32; 3]) -> Result<Element, Failure> {
    let region = Region::new(rect, FillRule::NonZero, tolerance()?)?;
    Ok(Element::Fill { region, color: Color::Srgb(OpaqueColor::new(rgb)), .. })
}

fn line_stroke(from: Point, to: Point, width: f64, rgb: [f32; 3]) -> Result<Element, Failure> {
    let path = Path::try_new(Line::new(from, to).to_path(0.01)).map_err(LineworkError::from)?;
    let pen = Pen { width: Width::try_new(width).map_err(|_| Failure::Missing("width"))?, color: Color::Srgb(OpaqueColor::new(rgb)), .. };
    Ok(Element::Stroke { path, pen, linetype: None })
}

fn simple_page(size: Size, layers: Vec<Layer>) -> Result<Page, Failure> { Ok(Page { size, unit: point_unit()?, layers, .. }) }

fn cmyk_profile_bytes() -> Result<Arc<[u8]>, Failure> {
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
    Ok(Arc::from(profile.encode()?))
}

fn cmyk_intent() -> Result<OutputIntent, Failure> { Ok(OutputIntent::new(cmyk_profile_bytes()?)?) }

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
