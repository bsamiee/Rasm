use core::assert_matches;
use core::panic::Location;
use std::borrow::Cow;

use approx::assert_abs_diff_eq;
use geo_types::Coord;
use hayro_interpret::InterpreterSettings;
use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys;
use kurbo::{Affine, Point, Rect, Size};
use lopdf::{Object, Stream, dictionary};
use nonempty_collections::nev;
use rasm_pdf::Document;
use rasm_pdf::editing::assembly::{Part, assemble};
use rasm_pdf::extraction::resources::inventory;
use rasm_pdf::measurement::geospatial::{self, Calibration, Georeference, RegistrationError};
use rasm_pdf::placement::Placement;
use rasm_pdf::prepress::parts::{self, Content, Parts};
use rasm_pdf::prepress::{Intent, Sheet, impose};
use rasm_site::crs::Crs;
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
    assert_abs_diff_eq!([point.x, point.y], [0.75_f64.mul_add(east - west, west), 0.2_f64.mul_add(north - south, south)], epsilon = tolerance.get());
    Ok(())
}

#[track_caller]
fn assert_image(document: &Document, page: usize, sample: Point) -> Result<(), Failure> {
    let rendered = inventory(document, page, &InterpreterSettings::default())?;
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
        let mercator = pdf.try_add_object(dictionary! { keys::TYPE => "PROJCS", "EPSG" => 3857 })?;
        let measure = |system: Object, points| dictionary! { keys::SUBTYPE => "GEO", "GCS" => system, "LPTS" => local, "GPTS" => points };
        let grid = measure(mercator.into(), projected);
        let shared = pdf.try_add_object(grid.clone())?;
        let degrees = measure(dictionary! { keys::TYPE => "GEOGCS", "EPSG" => 4326 }.into(), geographic);
        let image = pdf.try_add_object(Stream::new(
            dictionary! {
                keys::TYPE => "XObject", keys::SUBTYPE => "Image", keys::WIDTH => 2, keys::HEIGHT => 1,
                keys::COLORSPACE => "DeviceGray", keys::BITS_PER_COMPONENT => 8, keys::MEASURE => shared,
            },
            vec![0, 255],
        ))?;
        let viewport = |bounds: [i32; 4], fields: Object| Object::Dictionary(dictionary! { keys::BBOX => bounds.map(Object::from).to_vec(), keys::MEASURE => fields });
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
    let document = impose(&nev![Sheet { size, placements: vec![placement], intent: Intent::Assign(&profile), .. }, Sheet { size, placements: vec![placement], intent: Intent::Omit, .. },])?;
    assert_eq!(document.as_ref().version(), PdfVersion::Pdf20);
    assert_image(&document, 0, placement.transform * SAMPLE)?;
    assert_image(&document, 1, placement.transform * SAMPLE)
}

#[test]
fn indirect_viewports_keep_their_orientation_and_matrix_across_incomplete_entries() -> Result<(), Failure> {
    let source = raw_pdf([b""])?;
    let page = source.structure()?.page_iter().next().ok_or(Location::caller())?;
    let (document, ()) = source.rewrite(|pdf| {
        pdf.catalog_mut()?.set(keys::VERSION, "2.0");
        let east = pdf.try_add_object(1000)?;
        let left = pdf.try_add_object(110)?;
        let bounds = pdf.try_add_object(vec![Object::from(left), 20.into(), 10.into(), 70.into()])?;
        let matrix = pdf.try_add_object(vec![200.into(), 100.into(), 0.into(), 50.into(), 300.into(), 0.into(), 0.into(), 0.into(), 1.into(), Object::from(east), 2000.into(), 0.into()])?;
        let system = pdf.try_add_object(dictionary! { keys::TYPE => "PROJCS", "EPSG" => 3857 })?;
        let grid = pdf.try_add_object(dictionary! { keys::SUBTYPE => "GEO", "GCS" => system, "PCSM" => matrix })?;
        let missing = pdf.try_add_object(dictionary! { keys::MEASURE => grid })?;
        let singular = pdf.try_add_object(dictionary! {
            keys::BBOX => bounds,
            keys::MEASURE => dictionary! { keys::SUBTYPE => "GEO", "GCS" => system, "PCSM" => vec![Object::from(0); 12] },
        })?;
        let detail = pdf.try_add_object(dictionary! { keys::BBOX => bounds, keys::NAME => lopdf::text_string("West"), keys::MEASURE => grid })?;
        let views = pdf.try_add_object(vec![missing.into(), Object::Dictionary(dictionary! { keys::BBOX => bounds }), singular.into(), detail.into()])?;
        pdf.get_dictionary_mut(page)?.set(keys::VP, views);
        Ok(())
    })?;
    let mut views = geospatial::viewports(&document, 0)?.into_iter();
    assert_matches!(views.next(), Some(Err(RegistrationError::Bounds)));
    assert_matches!(views.next(), Some(Err(RegistrationError::Matrix)));
    let west = views.next().ok_or(Location::caller())??;
    assert_matches!(views.next(), None);
    let map = west.affine(as_const!(PositiveFinite, 0.0))?;
    assert_eq!((west.name.as_deref(), map.max_control_error), (Some("West"), None));
    assert_eq!(map.coordinate(Point::new(85.0, 55.0)), Some(Coord { x: 1075.0, y: 2175.0 }));
    Ok(())
}

#[test]
fn geographic_controls_ignore_projected_matrices_and_preserve_each_pair() -> Result<(), Failure> {
    let source = raw_pdf([b""])?;
    let page = source.structure()?.page_iter().next().ok_or(Location::caller())?;
    let (document, ()) = source.rewrite(|pdf| {
        pdf.catalog_mut()?.set(keys::VERSION, "2.0");
        let unit = pdf.try_add_object(1)?;
        let local = pdf.try_add_object(vec![0.into(), 0.into(), Object::from(unit), 0.into(), 1.into(), 1.into(), 0.into(), 1.into()])?;
        let degrees = pdf.try_add_object(dictionary! { keys::TYPE => "GEOGCS", "EPSG" => 4326 })?;
        let viewport = |points: Vec<Object>| {
            Object::Dictionary(dictionary! {
                keys::BBOX => [0, 0, 200, 100].map(Object::from).to_vec(),
                keys::MEASURE => dictionary! {
                    keys::SUBTYPE => "GEO", "GCS" => degrees, "DCS" => degrees, "LPTS" => local, "GPTS" => points, "PCSM" => "Unused",
                },
            })
        };
        let points = GEOGRAPHIC.map(Object::from);
        let mut broken = points.to_vec();
        broken.insert(2, Object::Null);
        pdf.get_dictionary_mut(page)?.set(keys::VP, vec![viewport(broken), viewport(points[..6].to_vec()), viewport(points.to_vec())]);
        Ok(())
    })?;
    let mut views = geospatial::viewports(&document, 0)?.into_iter();
    assert_matches!(views.next(), Some(Err(RegistrationError::Object(lopdf::Error::ObjectType { .. }))));
    let tolerance = as_const!(PositiveFinite, 1.0e-10);
    assert_matches!(views.next().ok_or(Location::caller())??.affine(tolerance), Err(RegistrationError::Controls));
    let reference = views.next().ok_or(Location::caller())??;
    assert_eq!(reference.display_crs()?, Some(Crs::WGS84));
    let coordinate = reference.affine(tolerance)?.coordinate(Point::new(50.0, 20.0)).ok_or(Location::caller())?;
    assert_abs_diff_eq!([coordinate.x, coordinate.y], [-1.75, 51.8], epsilon = tolerance.get());
    Ok(())
}

#[rstest]
#[case::geographic("EPSG:4326", [[-2.0, 45.0], [-1.0, 47.0], [0.0, 49.0]])]
#[case::legacy_projected("EPSG:3857", [[500_000.0, 2_000_000.0], [501_000.0, 2_003_000.0], [502_000.0, 2_006_000.0]])]
fn registration_rejects_controls_collinear_in_the_map_grid(#[case] definition: &'static str, #[case] world: [[f64; 2]; 3]) -> Result<(), Failure> {
    let source = raw_pdf([b""])?;
    let crs = Crs::try_from(Cow::Borrowed(definition)).map_err(RegistrationError::from)?;
    let [origin, east, south] = world.map(|[x, y]| Coord { x, y });
    let controls = [(Point::new(0.0, 0.0), origin), (Point::new(100.0, 0.0), east), (Point::new(0.0, 100.0), south)];
    let calibration = Calibration { area: Rect::new(0.0, 0.0, 100.0, 100.0), crs: &crs, controls: &controls, .. };
    assert_matches!(geospatial::register(&source, [(0, calibration)]), Err(RegistrationError::Controls));
    Ok(())
}
