use core::panic::Location;

use approx::assert_abs_diff_eq;
use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys;
use kurbo::{Affine, Point, Size};
use lopdf::{Object, Stream, dictionary};
use nonempty_collections::nev;
use rasm_pdf::Document;
use rasm_pdf::editing::assembly::{Part, assemble};
use rasm_pdf::extraction::resources::inventory;
use rasm_pdf::measurement::geospatial::{self, Georeference};
use rasm_pdf::placement::Placement;
use rasm_pdf::prepress::parts::{self, Content, Parts};
use rasm_pdf::prepress::{Intent, Sheet, impose};
use rstest::rstest;
use typed_floats::as_const;

use crate::errors::Failure;
use crate::fixtures::{cmyk_intent, raw_pdf};

// --- [VALUES] --------------------------------------------------------------------------

const GEOGRAPHIC: [f64; 8] = [51.0, -2.0, 51.0, -1.0, 52.0, -1.0, 52.0, -2.0];
const SAMPLE: Point = Point::new(36.0, 160.0);
const WEB_MERCATOR: [f64; 8] = {
    let (west, east) = (-222_638.981_587, -111_319.490_793);
    let (south, north) = (6_621_293.722_740, 6_800_125.454_397);
    [west, south, east, south, east, north, west, north]
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_projected(reference: &Georeference, sample: Point) -> Result<(), Failure> {
    let tolerance = as_const!(PositiveFinite, 0.001);
    let controls = reference.measure.geo_points.as_array::<8>().ok_or(Location::caller())?;
    assert_eq!(reference.measure.gcs.as_ref().and_then(|system| system.epsg), Some(3857));
    assert_abs_diff_eq!(*controls, WEB_MERCATOR, epsilon = tolerance.get());
    let point = reference.affine(tolerance)?.coordinate(sample).ok_or(Location::caller())?;
    let [west, south, east, _, _, north, ..] = WEB_MERCATOR;
    assert_abs_diff_eq!([point.x, point.y], [west + 0.75 * (east - west), south + 0.2 * (north - south)], epsilon = tolerance.get());
    Ok(())
}

#[track_caller]
fn assert_image(document: &Document, page: usize, sample: Point) -> Result<(), Failure> {
    let rendered = inventory(document, page, &Default::default())?;
    let [image] = rendered.images.as_array::<1>().ok_or(Location::caller())?;
    let map = geospatial::image(document, image)?.ok_or(Location::caller())?;
    assert_projected(&map, sample)
}

#[track_caller]
fn assert_registration(document: &Document, page: usize) -> Result<(), Failure> {
    let maps = geospatial::viewports(document, page)?.into_iter().collect::<Result<Vec<_>, _>>()?;
    let [shared, detail, geographic] = maps.as_array::<3>().ok_or(Location::caller())?;
    assert_projected(shared, SAMPLE)?;
    assert_projected(detail, Point::new(36.0, 260.0))?;
    assert_eq!(geographic.measure.geo_points, GEOGRAPHIC, "page {page}");
    assert_image(document, page, SAMPLE)
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn survey(version: PdfVersion) -> Result<Document, Failure> {
    let source = raw_pdf([b"q 80 0 0 40 40 20 cm /Survey Do Q"])?;
    let page = source.structure()?.page_iter().next().ok_or(Location::caller())?;
    let (document, ()) = source.rewrite(|pdf| {
        let geographic = pdf.try_add_object(GEOGRAPHIC.map(Object::from).to_vec())?;
        let projected = match version {
            PdfVersion::Pdf20 => {
                pdf.catalog_mut()?.set(keys::VERSION, "2.0");
                pdf.try_add_object(WEB_MERCATOR.map(Object::from).to_vec())?
            }
            _ => {
                pdf.catalog_mut()?.set(keys::EXTENSIONS, dictionary! { keys::ADBE => dictionary! { keys::BASE_VERSION => "1.7", keys::EXTENSION_LEVEL => 3 } });
                geographic
            }
        };
        let local = pdf.try_add_object([0, 0, 1, 0, 1, 1, 0, 1].map(Object::from).to_vec())?;
        let system = pdf.try_add_object(dictionary! { keys::TYPE => "PROJCS", "EPSG" => 3857 })?;
        let measure = |system: Object, points| dictionary! { keys::SUBTYPE => "GEO", "GCS" => system, "LPTS" => local, "GPTS" => points };
        let grid = measure(system.into(), projected);
        let shared = pdf.try_add_object(grid.clone())?;
        let degrees = measure(dictionary! { keys::TYPE => "GEOGCS", "EPSG" => 4326 }.into(), geographic);
        let image = pdf.try_add_object(Stream::new(dictionary! {
            keys::TYPE => "XObject", keys::SUBTYPE => "Image", keys::WIDTH => 2, keys::HEIGHT => 1,
            keys::COLORSPACE => "DeviceGray", keys::BITS_PER_COMPONENT => 8, keys::MEASURE => shared,
        }, vec![0, 255]))?;
        let viewport = |bounds: [i32; 4], measure: Object| Object::Dictionary(dictionary! { keys::BBOX => bounds.map(Object::from).to_vec(), keys::MEASURE => measure });
        let sheet = pdf.get_dictionary_mut(page)?;
        sheet.set(keys::CROP_BOX, [20, 10, 180, 90].map(Object::from).to_vec());
        sheet.set(keys::ROTATE, 90);
        sheet.set(keys::USER_UNIT, 2);
        sheet.set(keys::RESOURCES, dictionary! { keys::XOBJECT => dictionary! { "Survey" => image } });
        let bounds = [40, 20, 120, 60];
        sheet.set(keys::VP, vec![viewport(bounds, shared.into()), viewport([120, 20, 160, 60], grid.into()), viewport(bounds, degrees.into())]);
        Ok(())
    })?;
    Ok(document)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn assembly_projects_each_repeated_legacy_page_and_keeps_the_current_map() -> Result<(), Failure> {
    let legacy = Part { document: survey(PdfVersion::Pdf17)?, pages: Some(nev![0, 0]) };
    let current = Part { document: survey(PdfVersion::Pdf20)?, pages: None };
    let packet = assemble(nev![&legacy, &current, &legacy], "Survey")?;
    assert_eq!((packet.as_ref().version(), packet.page_count()), (PdfVersion::Pdf20, 5));
    (0..packet.page_count()).try_for_each(|page| assert_registration(&packet, page))
}

#[test]
fn document_part_metadata_and_projected_controls_share_the_page_revision() -> Result<(), Failure> {
    let source = survey(PdfVersion::Pdf17)?;
    let metadata = dictionary! { "MapSheet" => 17 };
    let (document, ()) = parts::edit(&source, |plan| {
        *plan = Some(Parts { root: parts::Part { content: Content::Pages(0..1), metadata: Some(metadata.clone()), .. }, .. });
        Ok(())
    })?;
    assert!(document.bytes().starts_with(source.bytes()));
    assert_eq!(document.as_ref().version(), PdfVersion::Pdf20);
    assert_eq!(parts::read(&document)?.and_then(|plan| plan.root.metadata), Some(metadata));
    assert_registration(&document, 0)
}

#[rstest]
#[case::legacy(PdfVersion::Pdf17)]
#[case::current(PdfVersion::Pdf20)]
fn per_sheet_intents_preserve_the_image_map_through_imposition(#[case] version: PdfVersion) -> Result<(), Failure> {
    let source = survey(version)?;
    let profile = cmyk_intent()?;
    let size = Size::new(260.0, 360.0);
    let placement = Placement { source: (&source, 0), transform: Affine::translate((50.0, 20.0)), .. };
    let document = impose(&nev![
        Sheet { size, placements: vec![placement], intent: Intent::Assign(&profile), .. },
        Sheet { size, placements: vec![placement], intent: Intent::Omit, .. },
    ])?;
    assert_eq!(document.as_ref().version(), PdfVersion::Pdf20);
    assert_image(&document, 0, placement.transform * SAMPLE)
}
