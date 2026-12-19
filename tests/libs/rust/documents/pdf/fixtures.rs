use std::sync::{Arc, LazyLock};

use color::OpaqueColor;
use fontdb::{Database, Source};
use hayro_syntax::object::dict::keys::ANNOTS;
use krilla::metadata::Metadata;
use kurbo::{Rect, Size};
use linesweeper::FillRule;
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary, text_string};
use moxcms::{ColorProfile, DataColorSpace, LutDataType, LutStore, LutType, LutWarehouse, Matrix3d, ProfileClass, ProfileText, RenderingIntent, Xyzd};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::regions::Region;
use rasm_drawing::{Color, Element, PositiveLength, Resolution};
use rasm_pdf::Document;
use rasm_pdf::authoring::Options;
use rasm_pdf::conformance::OutputIntent;
use rasm_pdf::proofs::Raster;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::{Length, LinearNumberDensity};
use uom::si::length::point_computer;
use uom::si::linear_number_density::per_inch;

use crate::errors::Failure;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.05);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn has_name(dictionary: &Dictionary, key: &[u8], expected: &[u8]) -> bool { dictionary.get(key).and_then(Object::as_name).ok() == Some(expected) }

pub(crate) fn point_unit() -> Result<PositiveLength, Failure> { Ok(PositiveLength::try_new(Length::new::<point_computer>(1.0))?) }

pub(crate) fn base_options() -> Result<&'static Options, Failure> {
    static OPTIONS: LazyLock<Result<Options, jiff::Error>> = LazyLock::new(|| {
        let created = "2026-06-15T12:00:00Z[UTC]".parse()?;
        let mut database = Database::new();
        typst_kit::fonts::embedded().for_each(|(font, _)| {
            database.load_font_source(Source::Binary(Arc::new(font.data().clone())));
        });
        Ok(Options { application: Arc::from("rasm-test"), metadata: Metadata::new().title("Test Document".to_owned()), created, fonts: Arc::new(database), tolerance: TOLERANCE, .. })
    });
    OPTIONS.as_ref().map_err(|error| error.clone().into())
}

pub(crate) fn rect_fill(rect: Rect, rgb: [f32; 3]) -> Result<Element, Failure> {
    let region = Region::new(rect, FillRule::NonZero, TOLERANCE)?;
    Ok(Element::Fill { region, color: Color::Srgb(OpaqueColor::new(rgb)), .. })
}

pub(crate) fn filled_layer(name: Arc<str>, fills: impl IntoIterator<Item = (Rect, [f32; 3])>) -> Result<Layer, Failure> {
    let elements = fills.into_iter().map(|(rect, rgb)| rect_fill(rect, rgb)).collect::<Result<_, _>>()?;
    Ok(Layer { name, elements, .. })
}

pub(crate) fn simple_page(size: Size, layers: Vec<Layer>) -> Result<Page, Failure> { Ok(Page { size, unit: point_unit()?, layers, .. }) }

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

pub(crate) fn raw_pages<const N: usize>(streams: [&[u8]; N]) -> Result<(lopdf::Document, [ObjectId; N]), Failure> {
    let mut pdf = lopdf::Document::with_version("1.7");
    let pages = pdf.try_new_object_id()?;
    let font = pdf.try_add_object(dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => "Helvetica" })?;
    let children = streams.try_map(|stream| {
        let content = pdf.try_add_object(Stream::new(Dictionary::new(), stream.to_vec()))?;
        pdf.try_add_object(dictionary! {
            "Type" => "Page", "Parent" => pages,
            "MediaBox" => [0, 0, 200, 100].map(Object::from).to_vec(),
            "Resources" => dictionary! { "Font" => dictionary! { "F1" => font } },
            "Contents" => content,
        })
    })?;
    pdf.set_object(pages, dictionary! { "Type" => "Pages", "Count" => i64::try_from(N)?, "Kids" => children.map(Object::from).to_vec() });
    let root = pdf.try_add_object(dictionary! { "Type" => "Catalog", "Pages" => pages })?;
    pdf.trailer.set("Root", root);
    Ok((pdf, children))
}

pub(crate) fn raw_pdf<const N: usize>(streams: [&[u8]; N]) -> Result<Document, Failure> { serialize(raw_pages(streams)?.0) }

pub(crate) fn serialize(mut pdf: lopdf::Document) -> Result<Document, Failure> {
    let mut bytes = Vec::new();
    pdf.save_to(&mut bytes)?;
    Ok(Document::new(bytes, None)?)
}

pub(crate) fn text_widget(pdf: &mut lopdf::Document, page: ObjectId, name: &str, value: &str, bounds: [i32; 4]) -> Result<Dictionary, Failure> {
    let widget = pdf.try_add_object(dictionary! {
        "Type" => "Annot", "Subtype" => "Widget", "FT" => "Tx",
        "T" => text_string(name), "V" => text_string(value), "P" => page,
        "Rect" => bounds.map(Object::from).to_vec(),
    })?;
    let page = pdf.get_dictionary_mut(page)?;
    match page.get_mut(ANNOTS) {
        Ok(annots) => annots.as_array_mut().map(|entries| entries.push(widget.into())),
        Err(lopdf::Error::DictKey(_)) => {
            page.set(ANNOTS, vec![Object::Reference(widget)]);
            Ok(())
        }
        Err(error) => Err(error),
    }?;
    Ok(dictionary! { "Fields" => vec![Object::Reference(widget)], "NeedAppearances" => true })
}
