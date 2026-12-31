use std::sync::{Arc, LazyLock};

use color::OpaqueColor;
use fontdb::{Database, Source};
use image::RgbaImage;
use krilla::metadata::Metadata;
use kurbo::{Rect, Size};
use linesweeper::FillRule;
use lopdf::{Dictionary, Object};
use moxcms::{ColorProfile, DataColorSpace, LutDataType, LutStore, LutType, LutWarehouse, Matrix3d, ProfileClass, ProfileText, RenderingIntent, Xyzd};
use pdf_oxide::signatures::SigningCredentials;
use pdf_writer::types::FieldType;
use pdf_writer::{Name, Pdf, Ref, TextStr};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::regions::Region;
use rasm_drawing::{Color, Element, PositiveLength, Resolution, Visibility};
use rasm_pdf::Document;
use rasm_pdf::authoring::Options;
use rasm_pdf::conformance::OutputIntent;
use rasm_pdf::proofs::{Raster, Renderer};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::{Length, LinearNumberDensity};
use uom::si::length::point_computer;
use uom::si::linear_number_density::per_inch;

use crate::errors::Failure;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const RAW_SIZE: [f32; 2] = [200.0, 100.0];
pub(crate) const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.05);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn has_name(dictionary: &Dictionary, key: &[u8], expected: &[u8]) -> bool { dictionary.get(key).and_then(Object::as_name).ok() == Some(expected) }

// --- [FIXTURES] ------------------------------------------------------------------------

pub(crate) fn self_signed_credentials() -> Result<SigningCredentials, Failure> {
    let key = rcgen::KeyPair::generate_for(&rcgen::PKCS_RSA_SHA256)?;
    let cert = rcgen::CertificateParams::new(vec!["signer.test".to_owned()])?.self_signed(&key)?;
    Ok(SigningCredentials::new(cert.der().to_vec(), key.serialize_der()))
}

pub(crate) fn simple_page(size: Size, layers: Vec<Layer>) -> Result<Page, Failure> { Ok(Page { size, unit: point_unit()?, layers, .. }) }
pub(crate) fn point_unit() -> Result<PositiveLength, Failure> { Ok(PositiveLength::try_new(Length::new::<point_computer>(1.0))?) }

pub(crate) fn filled_layer(name: Arc<str>, fills: impl IntoIterator<Item = (Rect, [f32; 3])>) -> Result<Layer, Failure> {
    let elements = fills.into_iter().map(|(rect, rgb)| rect_fill(rect, rgb)).collect::<Result<_, _>>()?;
    Ok(Layer { name, elements, .. })
}

pub(crate) fn rect_fill(rect: Rect, rgb: [f32; 3]) -> Result<Element, Failure> {
    let region = Region::new(rect, FillRule::NonZero, TOLERANCE)?;
    Ok(Element::Fill { region, color: Color::Srgb(OpaqueColor::new(rgb)), .. })
}

pub(crate) fn base_options() -> Result<&'static Options, Failure> {
    static OPTIONS: LazyLock<Result<Options, jiff::Error>> = LazyLock::new(|| {
        let created = "2026-06-15T12:00:00Z".parse()?;
        let mut database = Database::new();
        typst_kit::fonts::embedded().for_each(|(font, _)| {
            database.load_font_source(Source::Binary(Arc::new(font.data().clone())));
        });
        Ok(Options {
            application: Some(Arc::from("rasm-test")),
            metadata: Metadata::new().title("Test Document".to_owned()),
            created: Some(created),
            fonts: Some(Arc::new(database)),
            tolerance: TOLERANCE,
            ..
        })
    });
    OPTIONS.as_ref().map_err(|error| error.clone().into())
}

pub(crate) fn cmyk_intent() -> Result<OutputIntent, Failure> {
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

    let white_point = Xyzd::new(0.9642, 1.0, 0.8249);
    let mut profile = ColorProfile::default();
    profile.pcs = DataColorSpace::Xyz;
    profile.color_space = DataColorSpace::Cmyk;
    profile.profile_class = ProfileClass::OutputDevice;
    profile.rendering_intent = RenderingIntent::RelativeColorimetric;
    profile.white_point = white_point;
    profile.media_white_point = Some(white_point);
    profile.lut_a_to_b_perceptual = Some(a2b.clone());
    profile.lut_a_to_b_colorimetric = Some(a2b);
    profile.lut_b_to_a_perceptual = Some(b2a.clone());
    profile.lut_b_to_a_colorimetric = Some(b2a);
    profile.description = Some(ProfileText::PlainString("Rasm Test CMYK".to_owned()));
    profile.copyright = Some(ProfileText::PlainString("Test".to_owned()));
    Ok(OutputIntent::new(Arc::from(profile.encode()?))?)
}

pub(crate) fn raster(dpi: f64) -> Result<Raster, Failure> { Ok(Raster { resolution: Resolution::try_new(LinearNumberDensity::new::<per_inch>(dpi))?, .. }) }
pub(crate) fn page_image(document: &Document, index: usize) -> Result<RgbaImage, Failure> { Ok(Renderer::new(document, &raster(72.0)?)?.render(index, None)?.image) }

pub(crate) fn raw_pdf<const N: usize>(streams: [&[u8]; N]) -> Result<Document, Failure> { configured_pdf(RAW_SIZE, streams, |_, _| {}) }

pub(crate) fn configured_pdf<const N: usize>(size: [f32; 2], streams: [&[u8]; N], configure: impl FnMut(usize, &mut pdf_writer::writers::Page<'_>)) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, size, streams, configure)?;
    pdf.catalog(ids.bump()).pages(tree);
    Ok(Document::new(pdf.finish(), None)?)
}

pub(crate) fn raw_pages<const N: usize>(
    pdf: &mut Pdf,
    ids: &mut Ref,
    [width, height]: [f32; 2],
    streams: [&[u8]; N],
    mut configure: impl FnMut(usize, &mut pdf_writer::writers::Page<'_>),
) -> Result<(Ref, [Ref; N]), Failure> {
    let tree = ids.bump();
    let font = ids.bump();
    pdf.type1_font(font).base_font(Name(b"Helvetica"));
    let bounds = pdf_writer::Rect::new(0.0, 0.0, width, height);
    let pages = core::array::from_fn(|index| {
        let id = ids.bump();
        let content = ids.bump();
        pdf.stream(content, streams[index]);
        let mut page = pdf.page(id);
        page.parent(tree).media_box(bounds).contents(content);
        configure(index, &mut page);
        id
    });
    pdf.pages(tree).kids(pages).count(i32::try_from(N)?).resources().fonts().pair(Name(b"F1"), font);
    Ok((tree, pages))
}

pub(crate) fn optional_content<const N: usize>(pdf: &mut Pdf, ids: &mut Ref, groups: [(&str, Visibility); N]) -> (Ref, [Ref; N]) {
    let entries = groups.map(|(label, visibility)| {
        let id = ids.bump();
        pdf.indirect(id).dict().pair(Name(b"Type"), Name(b"OCG")).pair(Name(b"Name"), TextStr(label));
        (id, visibility)
    });
    let properties = ids.bump();
    let mut properties_dict = pdf.indirect(properties).dict();
    properties_dict.insert(Name(b"OCGs")).array().items(entries.map(|(id, _)| id));
    let mut config = properties_dict.insert(Name(b"D")).dict();
    config.pair(Name(b"BaseState"), Name(b"ON"));
    [(Visibility::Visible, Name(b"ON")), (Visibility::Hidden, Name(b"OFF"))].into_iter().for_each(|(state, key)| {
        config.insert(key).array().items(entries.into_iter().filter_map(|(id, visibility)| (state == visibility).then_some(id)));
    });
    (properties, entries.map(|(id, _)| id))
}

pub(crate) fn text_widget(pdf: &mut Pdf, widget: Ref, page: Ref, name: &str, value: &str, bounds: pdf_writer::Rect) {
    let mut field = pdf.form_field(widget);
    field.field_type(FieldType::Text).partial_name(TextStr(name)).text_value(TextStr(value));
    field.into_annotation().page(page).rect(bounds);
}
