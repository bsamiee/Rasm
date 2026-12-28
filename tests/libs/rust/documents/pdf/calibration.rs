use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::borrow::Cow;
use std::collections::BTreeMap;

use approx::assert_relative_eq;
use geo_types::Coord;
use hayro_syntax::object::dict::keys;
use krilla::geom;
use kurbo::{Affine, Line, Point, Rect, Shape, Size};
use linesweeper::FillRule;
use nonempty_collections::nev;
use pdf_writer::{Name, Pdf, Ref};
use rasm_drawing::{Placement, PositiveLength};
use rasm_drawing::pages::{Page, Scale, Viewport};
use rasm_drawing::regions::Region;
use rasm_pdf::authoring::{Options, Paper, author};
use rasm_pdf::editing::assembly::{Part, assemble};
use rasm_pdf::extraction::paths;
use rasm_pdf::measurement::geospatial::{self, RegistrationError};
use rasm_pdf::measurement::rectilinear::{Calibration, calibrate, locate, measures};
use rasm_pdf::{Document, PdfError};
use rasm_site::crs::Crs;
use typed_floats::as_const;
use uom::si::f64::Length;
use uom::si::length::{Units, foot, meter, point_computer};
use uom::si::ratio::ratio;

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, TOLERANCE, filled_layer, point_unit, raw_pages, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn drawing(placement: Affine) -> Result<Page, Failure> {
    let model = Rect::new(0.0, 0.0, 10.0, 10.0);
    let boundary = Region::new(placement.transform_rect_bbox(model), FillRule::NonZero, TOLERANCE)?;
    Ok(Page {
        size: Size::new(200.0, 100.0),
        unit: point_unit()?,
        viewports: vec![Viewport {
            boundary: Some(boundary),
            placement: Placement::try_new(placement)?,
            scale: Scale { paper: NonZero::<u32>::MIN, model: NonZero::<u32>::MIN },
            layers: vec![filled_layer("Survey".into(), [(model, [0.0; 3])])?],
        }],
        ..
    })
}

fn projected_survey(document: &Document) -> Result<Document, Failure> {
    let crs = Crs::try_from(Cow::Borrowed("EPSG:27700")).map_err(RegistrationError::from)?;
    let controls = [
        (Point::new(0.0, 0.0), Coord { x: 525_000.0, y: 180_000.0 }),
        (Point::new(100.0, 0.0), Coord { x: 527_000.0, y: 180_000.0 }),
        (Point::new(0.0, 100.0), Coord { x: 525_000.0, y: 178_000.0 }),
    ];
    Ok(geospatial::register(document, [(0, geospatial::Calibration { area: Rect::new(0.0, 0.0, 100.0, 100.0), crs: &crs, controls: &controls, .. })])?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn authored_anisotropic_quarter_turn_preserves_distance_and_area() -> Result<(), Failure> {
    let placement = Affine::new([0.0, 2.0, -3.0, 0.0, 60.0, 25.0]);
    let document = author([drawing(placement)?], &Options::new(TOLERANCE))?;
    let found = measures(&document, 0)?;
    let [measure] = found.as_array::<1>().ok_or(Location::caller())?;
    let bounds = Rect::new(30.0, 25.0, 60.0, 45.0);
    assert_eq!(measure.area, bounds);
    let actual = measure.distance(Line::new(placement * Point::ORIGIN, placement * Point::new(10.0, 10.0)));
    let side = Length::new::<point_computer>(10.0);
    assert_relative_eq!((actual / side).get::<ratio>(), 2.0_f64.sqrt(), epsilon = TOLERANCE.get());
    assert_relative_eq!((measure.area(&bounds) / (side * side)).get::<ratio>(), 1.0, epsilon = TOLERANCE.get());
    Ok(())
}

#[test]
fn authored_shear_requires_explicitly_disabling_rectilinear_measurement() -> Result<(), Failure> {
    let page = drawing(Affine::new([1.0, 0.0, 0.5, 1.0, 30.0, 15.0]))?;
    let options = Options::new(TOLERANCE);
    assert_matches!(author([&page], &options), Err(PdfError::MeasureGeometry(_)));
    let visual = author([&page], &Options { measurement_unit: None, ..options })?;
    assert_eq!(measures(&visual, 0)?.as_slice(), []);
    let layers = paths(&visual, [0], None, TOLERANCE)?;
    let [display] = layers.as_array::<1>().ok_or(Location::caller())?;
    let [art] = display.marks.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(Shape::bounding_box(&art.display_path()), Rect::new(30.0, 15.0, 45.0, 25.0));
    Ok(())
}

#[test]
fn authored_measurement_uses_the_native_surface_transform() -> Result<(), Failure> {
    let surface = geom::Size::from_wh(200.0, 180.0).ok_or(Location::caller())?;
    let options = Options { page_settings: BTreeMap::from([(0, Paper { surface: Some(surface), .. })]), ..Options::new(TOLERANCE) };
    let document = author([drawing(Affine::translate((30.0, 15.0)))?], &options)?;
    let layers = paths(&document, [0], None, TOLERANCE)?;
    let [display] = layers.as_array::<1>().ok_or(Location::caller())?;
    let [art] = display.marks.as_array::<1>().ok_or(Location::caller())?;
    let found = measures(&document, 0)?;
    let [measure] = found.as_array::<1>().ok_or(Location::caller())?;
    let bounds = art.display_path().bounding_box();
    assert_eq!(bounds, Rect::new(30.0, 15.0, 40.0, 25.0));
    assert_eq!(measure.area, bounds);
    assert_relative_eq!((measure.model * bounds.origin()).distance(Point::ORIGIN), 0.0, epsilon = TOLERANCE.get());
    Ok(())
}

#[test]
fn interleaved_calibration_keeps_units_order_and_page_geometry() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"", b"", b""], |index, page| {
        (index == 1).then(|| {
            page.crop_box(pdf_writer::Rect::new(20.0, 10.0, 180.0, 90.0)).rotate(90).pair(Name(keys::USER_UNIT), 2.0_f32);
        });
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let area = Rect::new(0.0, 0.0, 120.0, 90.0);
    let reference = Line::new((10.0, 30.0), (90.0, 30.0));
    let metric = Calibration { area, reference, distance: PositiveLength::try_new(Length::new::<meter>(12.0))?, unit: Units::meter, name: Some("Metric"), .. };
    let imperial = Calibration { distance: PositiveLength::try_new(Length::new::<foot>(12.0))?, unit: Units::foot, name: Some("Imperial"), ..metric };
    let updated = calibrate(&document, [(1, imperial), (0, imperial), (1, metric)])?;
    let first_page = measures(&updated, 0)?;
    let second_page = measures(&updated, 1)?;
    let [first] = first_page.as_array::<1>().ok_or(Location::caller())?;
    let [under, over] = second_page.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!(measures(&updated, 2)?.as_slice(), []);
    assert_eq!([first.name.as_deref(), under.name.as_deref(), over.name.as_deref()], [Some("Imperial"), Some("Imperial"), Some("Metric")]);
    assert_eq!(locate(&second_page, reference.p0), Some(over));
    assert_relative_eq!(first.distance(reference).get::<foot>(), 12.0, epsilon = 1.0e-8);
    assert_relative_eq!(under.distance(reference).get::<foot>(), 12.0, epsilon = 1.0e-8);
    assert_relative_eq!(over.distance(reference).get::<meter>(), 12.0, epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn assembly_preserves_the_secondary_pages_adobe_geospatial_extension() -> Result<(), Failure> {
    let cover = raw_pdf([b""])?;
    let survey = projected_survey(&raw_pdf([b""])?)?;
    let document = assemble(nev![Part { document: cover, pages: None }, Part { document: survey, pages: None }], "Test")?;
    let structure = document.structure()?;
    let extension = structure.catalog()?.get_deref(keys::EXTENSIONS, structure)?.as_dict()?.get_deref(keys::ADBE, structure)?.as_dict()?;
    assert_eq!(extension.get(keys::BASE_VERSION)?.as_name()?, b"1.7");
    assert_eq!(extension.get(keys::EXTENSION_LEVEL)?.as_i64()?, 3);
    assert_eq!(geospatial::viewports(&document, 0)?.len(), 0);
    let viewports = geospatial::viewports(&document, 1)?.into_iter().collect::<Result<Vec<_>, _>>()?;
    let [reference] = viewports.as_array::<1>().ok_or(Location::caller())?;
    let map = reference.affine(as_const!(PositiveFinite, 0.001))?;
    let point = map.coordinate(Point::new(40.0, 65.0)).ok_or(Location::caller())?;
    assert_relative_eq!(point.x, 525_800.0, epsilon = 0.001);
    assert_relative_eq!(point.y, 178_700.0, epsilon = 0.001);
    Ok(())
}

#[test]
fn invalid_latitude_is_reported_on_registration_and_reading() -> Result<(), Failure> {
    let bounds = Rect::new(0.0, 0.0, 100.0, 100.0);
    let source = raw_pdf([b""])?;
    let crs = Crs::try_from(Cow::Borrowed("EPSG:4326")).map_err(RegistrationError::from)?;
    let controls = [
        (Point::new(0.0, 100.0), Coord { x: -30.0, y: 70.0 }),
        (Point::new(100.0, 100.0), Coord { x: -10.0, y: 70.0 }),
        (Point::new(0.0, 0.0), Coord { x: -30.0, y: 95.0 }),
    ];
    let calibration = geospatial::Calibration { area: bounds, crs: &crs, controls: &controls, .. };
    assert_matches!(geospatial::register(&source, [(0, calibration)]), Err(RegistrationError::Latitude(95.0)));

    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        let mut viewports = page.insert(Name(keys::VP)).array();
        let mut viewport = viewports.push().dict();
        viewport.insert(Name(keys::BBOX)).array().items([0.0_f32, 0.0, 100.0, 100.0]);
        let mut measure = viewport.insert(Name(keys::MEASURE)).dict();
        measure.pair(Name(keys::SUBTYPE), Name(b"GEO"));
        measure.insert(Name(b"GCS")).dict().pair(Name(keys::TYPE), Name(b"GEOGCS")).pair(Name(b"EPSG"), 4326);
        measure.insert(Name(b"LPTS")).array().items([0.0_f32, 0.0, 1.0, 0.0, 0.0, 1.0]);
        measure.insert(Name(b"GPTS")).array().items([70.0_f32, -30.0, 70.0, -10.0, 95.0, -30.0]);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(keys::VERSION), Name(b"2.0"));
    let document = Document::new(pdf.finish(), None)?;
    let found = geospatial::viewports(&document, 0)?.into_iter().collect::<Result<Vec<_>, _>>()?;
    let [reference] = found.as_array::<1>().ok_or(Location::caller())?;
    assert_matches!(reference.affine(as_const!(PositiveFinite, 0.001)), Err(RegistrationError::Latitude(95.0)));
    Ok(())
}
