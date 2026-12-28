use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::borrow::Cow;

use approx::assert_relative_eq;
use geo_types::Coord;
use hayro_syntax::object::dict::keys;
use kurbo::{Affine, BezPath, Line, Point, QuadBez, Rect, Size};
use linesweeper::FillRule;
use pdf_oxide::object::ObjectRef;
use pdf_writer::{Array, Dict, Name, Pdf, Ref, TextStr};
use rasm_drawing::{Placement, PositiveLength};
use rasm_drawing::pages::{Page, Scale, Viewport};
use rasm_drawing::regions::Region;
use rasm_pdf::authoring::{Options, author};
use rasm_pdf::editing::annotations;
use rasm_pdf::extraction::resources::inventory;
use rasm_pdf::measurement::geospatial::{self, GeospatialError};
use rasm_pdf::measurement::rectilinear::{Calibration, Measure, calibrate, locate, measures};
use rasm_pdf::{Document, PdfError, Refusal, Subject};
use rasm_site::crs::{Context, Crs, Transformation};
use rasm_site::SiteError;
use rstest::rstest;
use typed_floats::as_const;
use uom::si::area::square_meter;
use uom::si::f64::Length;
use uom::si::length::{Units, foot, meter, point_computer};
use uom::si::ratio::ratio;

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, TOLERANCE, base_options, filled_layer, point_unit, raw_pages};

// --- [FIXTURES] ------------------------------------------------------------------------

fn with_viewports(write: impl Fn(&mut Array<'_>)) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| write(&mut page.insert(Name(keys::VP)).array()))?;
    pdf.catalog(ids.bump()).pages(tree);
    Ok(Document::new(pdf.finish(), None)?)
}

fn rectilinear(viewports: &mut Array<'_>, bounds: [f32; 4], name: Option<&str>, write: impl FnOnce(&mut Dict<'_>)) {
    let mut viewport = viewports.push().dict();
    viewport.insert(Name(keys::BBOX)).array().items(bounds);
    name.iter().for_each(|name| {
        viewport.pair(Name(keys::NAME), TextStr(name));
    });
    let mut measure = viewport.insert(Name(keys::MEASURE)).dict();
    measure.pair(Name(keys::SUBTYPE), Name(b"RL"));
    write(&mut measure);
}

fn number_format(measure: &mut Dict<'_>, axis: &[u8], unit: &str, factor: f32) { measure.insert(Name(axis)).array().push().dict().pair(Name(keys::U), TextStr(unit)).pair(Name(keys::C), factor); }

fn crs(code: u32) -> Result<Crs, SiteError> { Crs::try_from(Cow::Owned(format!("EPSG:{code}"))) }

fn projected(measure: &mut Dict<'_>, world: [f32; 8]) {
    measure.pair(Name(keys::SUBTYPE), Name(b"GEO"));
    measure.insert(Name(b"GCS")).dict().pair(Name(keys::TYPE), Name(b"PROJCS")).pair(Name(b"EPSG"), 3857);
    measure.insert(Name(b"LPTS")).array().items([0.0_f32, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 1.0]);
    measure.insert(Name(b"GPTS")).array().items(world);
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::metric(None, Length::new::<meter>(1.0))]
#[case::feet(Some(Units::foot), Length::new::<foot>(1.0))]
fn measures_round_trips_authored_viewport_scale_and_model_transform(#[case] selected: Option<Units>, #[case] expected: Length) -> Result<(), Failure> {
    let boundary = Region::new(Rect::new(20.0, 20.0, 120.0, 120.0), FillRule::NonZero, TOLERANCE)?;
    let scale = Scale { paper: NonZero::<u32>::MIN, model: const { NonZero::new(100).unwrap() } };
    let viewport = Viewport {
        boundary: Some(boundary),
        placement: Placement::try_new(Affine::translate((20.0, 20.0)))?,
        scale,
        layers: vec![filled_layer("Plan".into(), [(Rect::new(0.0, 0.0, 1000.0, 1000.0), [0.1; 3])])?],
    };
    let page = Page { size: Size::new(200.0, 200.0), unit: point_unit()?, viewports: vec![viewport], .. };
    let base = base_options()?.clone();
    let doc = author(&[page], &Options { measurement_unit: selected.or(base.measurement_unit), ..base })?;

    let found = measures(&doc, 0)?;
    assert_eq!(found.len(), 1);
    let measure = &found[0];
    assert_eq!(measure.ratio.as_deref(), Some("1:100"));
    assert_relative_eq!((measure.unit / expected).get::<ratio>(), 1.0, epsilon = 1.0e-9);
    assert_relative_eq!(measure.area.x0, 20.0, epsilon = 1.0e-4);
    assert_relative_eq!(measure.area.x1, 120.0, epsilon = 1.0e-4);

    let model_origin = measure.model * Point::new(20.0, 20.0);
    assert_relative_eq!(model_origin.x, 0.0, epsilon = 1.0e-4);
    assert_relative_eq!(model_origin.y, 0.0, epsilon = 1.0e-4);

    assert_relative_eq!((measure.model * Point::new(120.0, 20.0)).x, (Length::new::<point_computer>(100.0 * 100.0) / expected).get::<ratio>(), epsilon = 1.0e-4);
    Ok(())
}

#[rstest]
#[case(false)]
#[case(true)]
fn measured_detail_observes_the_exact_viewport_clip(#[case] angled: bool) -> Result<(), Failure> {
    let mut outline = BezPath::new();
    outline.move_to((20.0, 20.0));
    outline.line_to((120.0, 20.0));
    match angled {
        true => outline.line_to((40.0, 120.0)),
        false => {
            outline.line_to((120.0, 40.0));
            outline.line_to((40.0, 40.0));
            outline.line_to((40.0, 120.0));
            outline.line_to((20.0, 120.0));
        }
    }
    outline.close_path();
    let detail = Region::new(outline, FillRule::NonZero, TOLERANCE)?;
    let viewport = |boundary, model, color| {
        Ok::<_, Failure>(Viewport {
            boundary,
            placement: Placement::default(),
            scale: Scale { paper: NonZero::<u32>::MIN, model: NonZero::new(model).ok_or(Location::caller())? },
            layers: vec![filled_layer("Geometry".into(), [(Rect::new(0.0, 0.0, 10_000.0, 10_000.0), color)])?],
        })
    };
    let page = Page {
        size: Size::new(200.0, 200.0),
        unit: point_unit()?,
        viewports: vec![viewport(None, 100, [0.2; 3])?, viewport(Some(detail), 20, [0.5; 3])?],
        ..
    };
    let sheet = [&page];
    let base = base_options()?;
    match angled {
        true => {
            assert_matches!(author(sheet, base), Err(PdfError::MeasureBoundary(_)));
            let visual = author(sheet, &Options { measurement_unit: None, ..base.clone() })?;
            assert!(measures(&visual, 0)?.is_empty());
        }
        false => {
            let document = author(sheet, base)?;
            let definitions = measures(&document, 0)?;
            assert_eq!(locate(&definitions, Point::new(30.0, 90.0)).and_then(|metric| metric.ratio.as_deref()), Some("1:20"));
            assert_eq!(locate(&definitions, Point::new(80.0, 90.0)).and_then(|metric| metric.ratio.as_deref()), Some("1:100"));
        }
    }
    Ok(())
}

#[test]
fn measures_handles_anisotropic_y_scale_axis_flip_and_locate_topmost_overlap() -> Result<(), Failure> {
    let doc = with_viewports(|viewports| {
        rectilinear(viewports, [0.0, 0.0, 200.0, 100.0], Some("Back"), |measure| {
            measure.pair(Name(keys::R), TextStr("1:1")).pair(Name(keys::CYX), 0.001_f32);
            number_format(measure, keys::X, "m", 0.5);
            number_format(measure, keys::Y, "mm", 2000.0);
        });
        rectilinear(viewports, [100.0, 100.0, 20.0, 20.0], Some("Front"), |measure| {
            measure.insert(Name(keys::O)).array().items([100.0_f32; 2]);
            number_format(measure, keys::X, "m", 1.0);
        });
    })?;

    let found = measures(&doc, 0)?;
    assert_eq!(found.len(), 2);

    let back = &found[0];
    assert_eq!(back.name.as_deref(), Some("Back"));
    let back_delta_x = (back.model * Point::new(10.0, 100.0)) - (back.model * Point::new(0.0, 100.0));
    let back_delta_y = (back.model * Point::new(0.0, 90.0)) - (back.model * Point::new(0.0, 100.0));
    assert_relative_eq!(back_delta_x.x, 5.0, epsilon = 1.0e-4);
    assert_relative_eq!(back_delta_y.y, 20.0, epsilon = 1.0e-4);
    let diagonal = Line::new((0.0, 100.0), (10.0, 90.0));
    assert_relative_eq!(back.distance(diagonal).get::<meter>(), 5.0_f64.hypot(20.0), epsilon = 1.0e-4);
    assert_relative_eq!(back.area(&Rect::new(0.0, 90.0, 10.0, 100.0)).get::<square_meter>(), 100.0, epsilon = 1.0e-4);

    let front = &found[1];
    assert_eq!(front.name.as_deref(), Some("Front"));
    let front_delta_x = (front.model * Point::new(40.0, 40.0)) - (front.model * Point::new(30.0, 40.0));
    assert_relative_eq!(front_delta_x.x, -10.0, epsilon = 1.0e-4);

    let hit_overlap: Option<&Measure> = locate(&found, Point::new(50.0, 50.0));
    assert_eq!(hit_overlap.and_then(|measure| measure.name.as_deref()), Some("Front"), "locate picks topmost (last) overlapping viewport");
    let hit_back = locate(&found, Point::new(180.0, 80.0));
    assert_eq!(hit_back.and_then(|measure| measure.name.as_deref()), Some("Back"));
    assert_eq!(locate(&found, Point::new(500.0, 500.0)), None);
    Ok(())
}

#[test]
fn calibration_extends_a_rotated_sheet_without_rewriting_its_viewports() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        page.crop_box(pdf_writer::Rect::new(20.0, 10.0, 180.0, 90.0)).rotate(90).pair(Name(b"UserUnit"), 2.0_f32);
        rectilinear(&mut page.insert(Name(keys::VP)).array(), [20.0, 10.0, 180.0, 90.0], Some("Existing"), |measure| {
            number_format(measure, keys::X, "mm", 1.0);
        });
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let reference = Line::new((20.0, 40.0), (100.0, 40.0));
    let area = Rect::new(10.0, 30.0, 150.0, 200.0);
    let calibrated = calibrate(&document, [(0, Calibration { area, reference, distance: PositiveLength::try_new(Length::new::<meter>(12.0))?, unit: Units::meter, name: Some("Field survey"), .. })])?;
    assert_eq!(&calibrated.bytes()[..document.bytes().len()], document.bytes());
    let found = measures(&calibrated, 0)?;
    let [existing, survey] = found.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!(existing.name.as_deref(), Some("Existing"));
    assert_eq!(locate(&found, reference.p0).and_then(|measure| measure.name.as_deref()), Some("Field survey"));
    assert_relative_eq!(survey.distance(reference).get::<meter>(), 12.0, epsilon = 1.0e-5);
    assert_relative_eq!(survey.distance(Line::new(reference.p0, (80.0, 120.0))).get::<meter>(), 15.0, epsilon = 1.0e-5);
    assert_relative_eq!(survey.area(&Rect::new(30.0, 50.0, 70.0, 80.0)).get::<square_meter>(), 27.0, epsilon = 1.0e-5);
    assert_relative_eq!((survey.model * reference.p0).distance(Point::ORIGIN), 0.0, epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn measures_honors_explicit_cyx_conversion_between_axis_units() -> Result<(), Failure> {
    let document = with_viewports(|viewports| {
        rectilinear(viewports, [0.0, 0.0, 200.0, 100.0], None, |measure| {
            measure.pair(Name(keys::CYX), 0.305_f32);
            number_format(measure, keys::X, "m", 0.5);
            number_format(measure, keys::Y, "survey-grid feet", 10.0);
        });
    })?;
    let found = measures(&document, 0)?;
    let [measure] = found.as_array::<1>().ok_or(Location::caller())?;
    assert_relative_eq!(measure.unit.get::<meter>(), 1.0, epsilon = 1.0e-9);
    let point = measure.model * Point::new(10.0, 90.0);
    assert_relative_eq!(point.x, 5.0, epsilon = 1.0e-5);
    assert_relative_eq!(point.y, 30.5, epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn measures_refuses_unknown_unit_string() -> Result<(), Failure> {
    let doc = with_viewports(|viewports| rectilinear(viewports, [0.0, 0.0, 100.0, 100.0], None, |measure| number_format(measure, keys::X, "furlongs", 1.0)))?;
    assert_matches!(
        measures(&doc, 0),
        Err(PdfError::Refused(errors)) if matches!(
            errors.first(),
            (Subject::Page(0), PdfError::Named { name, refusal: Refusal::Unit }) if name.as_ref() == "furlongs"
        )
    );
    Ok(())
}

#[test]
fn two_reference_lengths_calibrate_coordinates_polylines_and_curves() -> Result<(), Failure> {
    let document = crate::fixtures::raw_pdf([b""])?;
    let start = Point::new(20.0, 20.0);
    let east = Point::new(100.0, 20.0);
    let south = Point::new(100.0, 80.0);
    let length = |value| PositiveLength::try_new(Length::new::<meter>(value));
    let calibration = Calibration {
        area: Rect::new(20.0, 20.0, 100.0, 80.0),
        reference: Line::new(start, south),
        distance: length(208.0_f64.sqrt())?,
        transverse: Some((Line::new(east, south), length(12.0)?)),
        unit: Units::meter,
        ..
    };
    let ambiguous = calibrate(&document, [(0, Calibration { transverse: Some((Line::new(south, start), calibration.distance)), ..calibration })]);
    assert_matches!(ambiguous, Err(PdfError::MeasureGeometry(_)));
    let calibrated = calibrate(&document, [(0, calibration)])?;
    let found = measures(&calibrated, 0)?;
    let [measure] = found.as_array::<1>().ok_or(Location::caller())?;
    let [x, y] = measure.coordinates(south);
    assert_relative_eq!(x.get::<meter>(), 8.0, epsilon = 1.0e-8);
    assert_relative_eq!(y.get::<meter>(), -12.0, epsilon = 1.0e-8);
    assert_relative_eq!(measure.display_point([x, y]).distance(south), 0.0, epsilon = 1.0e-8);
    let open = [kurbo::PathEl::MoveTo(start), kurbo::PathEl::LineTo(east), kurbo::PathEl::LineTo(south)].into_iter().collect::<BezPath>();
    let mut closed = open.clone();
    closed.close_path();
    let accuracy = length(1.0e-7)?;
    assert_relative_eq!(measure.perimeter(&open, accuracy).get::<meter>(), 20.0, epsilon = 1.0e-8);
    assert_relative_eq!(measure.perimeter(&closed, accuracy).get::<meter>(), 20.0 + 208.0_f64.sqrt(), epsilon = 1.0e-8);
    assert_relative_eq!(measure.area(&closed).get::<square_meter>(), 48.0, epsilon = 1.0e-8);
    let curve = QuadBez::new(start, Point::new(30.0, 20.0), Point::new(40.0, 25.0));
    let expected = 2.0_f64.sqrt() + 1.0_f64.asinh();
    assert_relative_eq!(measure.perimeter(&curve, accuracy).get::<meter>(), expected, epsilon = 1.0e-7);
    Ok(())
}

#[rstest]
#[case(false)]
#[case(true)]
fn dimension_annotations_reuse_the_physical_model(#[case] curve: bool) -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [line, polygon] = core::array::from_fn(|_| ids.bump());
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        page.rotate(90).pair(Name(b"UserUnit"), 2.0_f32);
        page.annotations([line, polygon]);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(keys::VERSION), Name(b"2.0"));
    [(line, b"Line".as_slice(), b"L".as_slice(), vec![40.0_f32, 20.0, 80.0, 20.0]), (polygon, b"Polygon".as_slice(), b"Vertices".as_slice(), vec![40.0, 20.0, 80.0, 20.0, 80.0, 50.0])].into_iter().for_each(|(id, kind, key, points)| {
        let mut shape = pdf.indirect(id).dict();
        shape.pair(Name(keys::TYPE), Name(b"Annot")).pair(Name(keys::SUBTYPE), Name(kind));
        let top = match curve && id == polygon { true => 100.0, false => 50.0 };
        shape.insert(Name(keys::RECT)).array().items([40.0_f32, 20.0, 80.0, top]);
        shape.insert(Name(key)).array().items(points);
        (curve && id == polygon).then(|| {
            let mut path = shape.insert(Name(b"Path")).array();
            path.push().array().items([40.0_f32, 20.0]);
            path.push().array().items([70.0_f32, 20.0, 75.0, 20.0, 80.0, 20.0]);
            path.push().array().items([80.0_f32, 100.0]);
        });
        let mut measure = shape.insert(Name(keys::MEASURE)).dict();
        measure.pair(Name(keys::SUBTYPE), Name(b"RL"));
        number_format(&mut measure, keys::X, "m", 0.2);
        number_format(&mut measure, keys::Y, "m", 0.4);
    });
    let document = Document::new(pdf.finish(), None)?;
    let pages = annotations::read(&document, [0])?;
    let [annotations] = pages.as_array::<1>().ok_or(Location::caller())?;
    let [line, polygon] = annotations.as_array::<2>().ok_or(Location::caller())?;
    let accuracy = PositiveLength::try_new(Length::new::<meter>(1.0e-7))?;
    let (metric, geometry) = rasm_pdf::measurement::rectilinear::annotation(&document, line)?.ok_or(Location::caller())?;
    assert_relative_eq!(metric.perimeter(&geometry, accuracy).get::<meter>(), 8.0, epsilon = 1.0e-6);
    let (metric, geometry) = rasm_pdf::measurement::rectilinear::annotation(&document, polygon)?.ok_or(Location::caller())?;
    let expected = match curve { true => 128.0, false => 48.0 };
    assert_relative_eq!(metric.area(&geometry).get::<square_meter>(), expected, epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn geospatial_viewport_uses_rotated_crop_and_a_nonrectangular_neatline() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        page.crop_box(pdf_writer::Rect::new(20.0, 10.0, 180.0, 90.0)).rotate(90).pair(Name(b"UserUnit"), 2.0_f32);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(keys::VERSION), Name(b"2.0"));
    let document = Document::new(pdf.finish(), None)?;
    let crs = crs(3395).map_err(GeospatialError::from)?;
    let (east, north) = (1_200_000.0, 4_500_000.0);
    let controls = [
        (Point::new(20.0, 40.0), Coord { x: east, y: north }),
        (Point::new(100.0, 40.0), Coord { x: east + 160.0, y: north - 80.0 }),
        (Point::new(20.0, 140.0), Coord { x: east + 200.0, y: north + 300.0 }),
    ];
    let registered = geospatial::register(&document, [(0, geospatial::Calibration {
        area: Rect::new(20.0, 40.0, 100.0, 140.0),
        crs: &crs,
        controls: &controls,
        neatline: &[controls[0].0, controls[1].0, controls[2].0],
        name: Some("Survey"),
    })])?;
    assert_eq!(&registered.bytes()[..document.bytes().len()], document.bytes());
    let raw = registered.engine()?.page_viewports(0)?;
    let [viewport] = raw.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(viewport.bbox, [40.0, 20.0, 90.0, 60.0]);
    let reference = geospatial::viewports(&registered, 0)?.into_iter().next().ok_or(Location::caller())??;
    assert_eq!(reference.name.as_deref(), Some("Survey"));
    let map = reference.affine(as_const!(PositiveFinite, 0.000_01))?;
    assert_eq!(map.crs, crs);
    let sample = Point::new(40.0, 60.0);
    let coordinate = map.coordinate(sample).ok_or(Location::caller())?;
    assert_relative_eq!(coordinate.x, east + 80.0, epsilon = 1.0e-6);
    assert_relative_eq!(coordinate.y, north + 40.0, epsilon = 1.0e-6);
    assert_relative_eq!(map.page_point(coordinate).ok_or(Location::caller())?.distance(sample), 0.0, epsilon = 1.0e-8);
    assert_eq!(map.coordinate(Point::new(95.0, 135.0)), None);
    Ok(())
}

#[test]
fn adobe_extension_uses_the_projected_crss_geographic_base() -> Result<(), Failure> {
    let source = crate::fixtures::raw_pdf([b""])?;
    let geodetic = crs(4277).map_err(GeospatialError::from)?;
    let crs = crs(27700).map_err(GeospatialError::from)?;
    let to_geographic = Transformation::new(crs.clone(), geodetic, Context::default()).map_err(GeospatialError::from)?;
    let controls = [
        (Point::new(0.0, 0.0), Coord { x: 525_000.0, y: 180_000.0 }),
        (Point::new(100.0, 0.0), Coord { x: 527_000.0, y: 180_000.0 }),
        (Point::new(0.0, 100.0), Coord { x: 525_000.0, y: 178_000.0 }),
    ];
    let registered = geospatial::register(&source, [(0, geospatial::Calibration { area: Rect::new(0.0, 0.0, 100.0, 100.0), crs: &crs, controls: &controls, .. })])?;
    assert_eq!(registered.as_ref().version(), hayro_syntax::PdfVersion::Pdf17);
    let structure = registered.structure()?;
    let level = structure.catalog()?.get_deref(b"Extensions", structure)?.as_dict()?.get_deref(b"ADBE", structure)?.as_dict()?.get(b"ExtensionLevel")?.as_i64()?;
    assert_eq!(level, 3);
    let raw = registered.engine()?.page_viewports(0)?;
    let measure = raw.first().and_then(|viewport| viewport.measure.as_ref()).ok_or(Location::caller())?;
    assert_matches!(measure, pdf_oxide::measure::Measure::Geospatial(_));
    let reach = to_geographic.coordinate(controls[0].1).map_err(GeospatialError::from)?;
    let pdf_oxide::measure::Measure::Geospatial(measure) = measure else { return Err(Location::caller().into()) };
    assert_relative_eq!(measure.geo_points[0], reach.y, epsilon = 1.0e-8);
    assert_relative_eq!(measure.geo_points[1], reach.x, epsilon = 1.0e-8);
    let reference = geospatial::viewports(&registered, 0)?.into_iter().next().ok_or(Location::caller())??;
    let map = reference.affine(as_const!(PositiveFinite, 0.001))?;
    let result = map.coordinate(Point::new(40.0, 65.0)).ok_or(Location::caller())?;
    assert_relative_eq!(result.x, 525_800.0, epsilon = 0.001);
    assert_relative_eq!(result.y, 178_700.0, epsilon = 0.001);
    Ok(())
}

#[test]
fn adobe_extension_stores_degrees_for_a_base_crs_defined_in_grads() -> Result<(), Failure> {
    let document = crate::fixtures::raw_pdf([b""])?;
    let crs = crs(27572).map_err(GeospatialError::from)?;
    let controls = [
        (Point::new(0.0, 0.0), Coord { x: 600_000.0, y: 2_200_000.0 }),
        (Point::new(100.0, 0.0), Coord { x: 602_000.0, y: 2_200_000.0 }),
        (Point::new(0.0, 100.0), Coord { x: 600_000.0, y: 2_198_000.0 }),
    ];
    let registered = geospatial::register(&document, [(0, geospatial::Calibration { area: Rect::new(0.0, 0.0, 100.0, 100.0), crs: &crs, controls: &controls, .. })])?;
    let raw = registered.engine()?.page_viewports(0)?;
    let Some(pdf_oxide::measure::Measure::Geospatial(measure)) = raw.first().and_then(|viewport| viewport.measure.as_ref()) else { return Err(Location::caller().into()) };
    assert_relative_eq!(measure.geo_points[0], 46.8, epsilon = 1.0e-8);
    assert_relative_eq!(measure.geo_points[1], 0.0, epsilon = 1.0e-8);
    let reference = geospatial::viewports(&registered, 0)?.into_iter().next().ok_or(Location::caller())??;
    let map = reference.affine(as_const!(PositiveFinite, 0.001))?;
    let result = map.coordinate(Point::new(40.0, 65.0)).ok_or(Location::caller())?;
    assert_relative_eq!(result.x, 600_800.0, epsilon = 0.001);
    assert_relative_eq!(result.y, 2_198_700.0, epsilon = 0.001);
    Ok(())
}

#[test]
fn projected_matrix_takes_precedence_and_unmodelled_controls_report_residual() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let world = [1000.0_f32, 2000.0, 1200.0, 2100.0, 1050.0, 2300.0, 1290.0, 2400.0];
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        let mut viewports = page.insert(Name(keys::VP)).array();
        [false, true].into_iter().for_each(|use_matrix| {
            let mut viewport = viewports.push().dict();
            viewport.insert(Name(keys::BBOX)).array().items([10.0_f32, 20.0, 110.0, 70.0]);
            let mut measure = viewport.insert(Name(keys::MEASURE)).dict();
            projected(&mut measure, world);
            use_matrix.then(|| {
                measure.insert(Name(b"PCSM")).array().items([200, 100, 0, 50, 300, 0, 0, 0, 1, 1000, 2000, 0]);
            });
        });
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(keys::VERSION), Name(b"2.0"));
    let document = Document::new(pdf.finish(), None)?;
    let viewports = geospatial::viewports(&document, 0)?;
    let [control, precision] = viewports.as_array::<2>().ok_or(Location::caller())?;
    let (Ok(control), Ok(precision)) = (control, precision) else { return Err(Location::caller().into()) };
    let exact = as_const!(PositiveFinite, 0.0);
    let result = control.affine(exact);
    assert_matches!(result, Err(GeospatialError::Residual { observed, .. }) if observed > 1.0);
    let map = precision.affine(exact)?;
    assert_eq!(map.max_control_error, None);
    let point = Point::new(60.0, 55.0);
    let coordinate = map.coordinate(point).ok_or(Location::caller())?;
    assert_relative_eq!(coordinate.x, 1125.0);
    assert_relative_eq!(coordinate.y, 2200.0);
    Ok(())
}

#[test]
fn geospatial_fit_uses_redundant_controls_independently_of_order() -> Result<(), Failure> {
    let document = crate::fixtures::raw_pdf([b""])?;
    let crs = crs(3857).map_err(GeospatialError::from)?;
    let controls = [
        (0.0, 0.0, 0.0), (50.0, 0.0, 0.0), (100.0, 0.0, 0.0),
        (0.0, 100.0, 0.0), (50.0, 100.0, 0.0), (100.0, 100.0, 0.0),
        (50.0, 50.0, 7.0),
    ].map(|(x, y, noise)| (Point::new(x, y), Coord { x: 600_000.0 + 8.0 * x + noise, y: 2_000_000.0 - 2.0 * y }));
    let mut reversed = controls;
    reversed.reverse();
    let calibrate = |controls| geospatial::Calibration { area: Rect::new(0.0, 0.0, 100.0, 100.0), crs: &crs, controls, .. };
    let refused = geospatial::register(&document, [(0, calibrate(&controls[..3]))]);
    assert_matches!(refused, Err(GeospatialError::Controls));
    let registered = geospatial::register(&document, [(0, calibrate(&controls)), (0, calibrate(&reversed))])?;
    let [first, second]: [geospatial::Georeference; 2] = geospatial::viewports(&registered, 0)?.into_iter().collect::<Result<Vec<_>, _>>()?.try_into().map_err(|_| Location::caller())?;
    let tolerance = as_const!(PositiveFinite, 6.001);
    let sample = Point::new(20.0, 30.0);
    for reference in [&first, &second] {
        let map = reference.affine(tolerance)?;
        let coordinate = map.coordinate(sample).ok_or(Location::caller())?;
        assert_relative_eq!(coordinate.x, 600_161.0, epsilon = 1.0e-7);
        assert_relative_eq!(coordinate.y, 1_999_940.0, epsilon = 1.0e-7);
        assert_relative_eq!(map.max_control_error.ok_or(Location::caller())?, 6.0, epsilon = 1.0e-7);
    }
    Ok(())
}

#[test]
fn geospatial_xobjects_reuse_form_placement_and_rendered_image_clipping() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [xform, image] = core::array::from_fn(|_| ids.bump());
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"q 0 0 75 100 re W n 80 0 0 20 20 10 cm /Survey Do Q"], |_, page| {
        page.resources().x_objects().pair(Name(b"Survey"), image);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(keys::VERSION), Name(b"2.0"));
    let world = [1000.0_f32, 2000.0, 1200.0, 2100.0, 1050.0, 2300.0, 1250.0, 2400.0];
    {
        let mut form = pdf.form_xobject(xform, b"");
        form.bbox(pdf_writer::Rect::new(10.0, 20.0, 30.0, 60.0));
        form.resources();
        projected(&mut form.insert(Name(keys::MEASURE)).dict(), world);
    }
    {
        let mut image = pdf.image_xobject(image, &[0, 1, 2, 3, 4, 5]);
        image.width(3).height(2).bits_per_component(8).color_space().device_gray();
        projected(&mut image.insert(Name(keys::MEASURE)).dict(), world);
    }
    let document = Document::new(pdf.finish(), None)?;
    let rendered = inventory(&document, 0, &Default::default())?;
    let [placement] = rendered.images.as_array::<1>().ok_or(Location::caller())?;
    let image = geospatial::image(&document, placement)?.ok_or(Location::caller())?;
    let fit = as_const!(PositiveFinite, 0.000_01);
    let map = image.affine(fit)?;
    let coordinate = map.coordinate(Point::new(60.0, 80.0)).ok_or(Location::caller())?;
    assert_relative_eq!(coordinate.x, 1125.0);
    assert_relative_eq!(coordinate.y, 2200.0);
    assert_eq!(map.coordinate(Point::new(83.0, 80.0)), None);
    let form = geospatial::xobject(&document, 0, ObjectRef::new(u32::try_from(xform.get())?, 0), Affine::new([2.0, 0.0, 0.0, 0.5, 35.0, 10.0]))?.ok_or(Location::caller())?;
    let map = form.affine(fit)?;
    let coordinate = map.coordinate(Point::new(75.0, 70.0)).ok_or(Location::caller())?;
    assert_relative_eq!(coordinate.x, 1125.0);
    assert_relative_eq!(coordinate.y, 2200.0);
    Ok(())
}
