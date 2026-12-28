use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::{Point, Rect, Size};
use pdf_oxide::extractors::warnings::WarningCategory;
use pdf_oxide::rendering::{DEFAULT_MAX_OUTPUT_PIXELS, TacReport};
use pdf_writer::types::OutputIntentSubtype;
use pdf_writer::{Finish as _, Name, Pdf, Ref, TextStr};
use rasm_pdf::conformance::OutputIntent;
use rasm_pdf::prepress::preview::{Inks, Preview};
use rasm_pdf::prepress::separations::Output;
use rasm_pdf::{Document, PageError, PdfError};
use rstest::rstest;
use typed_floats::as_const;
use uom::si::area::square_inch;

use crate::errors::Failure;
use crate::fixtures::{cmyk_intent, raw_pages, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn mixed_sheet(alpha: f32, profile: Option<&OutputIntent>) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let opacity = ids.bump();
    pdf.ext_graphics(opacity).non_stroking_alpha(alpha).overprint_fill(true);
    let inks = [Name(b"Foil"), Name(b"Cut"), Name(b"Varnish"), Name(b"White")].map(|name| {
        let id = ids.bump();
        let mut spot = pdf.color_space(id).separation(name);
        spot.alternate_color_space().device_gray();
        spot.tint_exponential().domain([0.0, 1.0]).c0([1.0]).c1([0.0]).n(1.0);
        (name, id)
    });
    let content = b"1 0 0 0 k 0 0 425 700 re f /Foil cs 1 scn 425 0 425 700 re f /Fade gs /Cut cs 1 scn 420 0 10 700 re f";
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [850.0, 700.0], [content], |_, page| {
        page.rotate(90).user_unit(2.0);
        let mut resources = page.resources();
        resources.color_spaces().pairs(inks);
        resources.ext_g_states().pair(Name(b"Fade"), opacity);
    })?;
    let icc = profile.map(|intent| {
        let id = ids.bump();
        pdf.icc_profile(id, &intent.data).n(4);
        id
    });
    let mut catalog = pdf.catalog(ids.bump());
    catalog.pages(tree);
    icc.into_iter().for_each(|id| {
        catalog.output_intents().push().subtype(OutputIntentSubtype::PDFX).output_condition_identifier(TextStr("Custom")).dest_output_profile(id);
    });
    catalog.finish();
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::one_sample(72)]
#[case::two_samples(144)]
fn region_ink_area_tracks_fractional_pixels_independent_of_resolution(#[case] dpi: u32) -> Result<(), Failure> {
    let document = raw_pdf([b"1 0 0 0 k 0 28 72 72 re f"])?;
    let mut pages = Output::All.pages(&document, [0, 3], NonZero::new(dpi).ok_or(Location::caller())?)?;
    let page = pages.next().ok_or(Location::caller())??;
    let cyan = page.ink_areas(Rect::new(0.25, -1.0, 36.25, 73.0)).find(|(name, _)| *name == "Cyan").ok_or(Location::caller())?.1;
    assert_abs_diff_eq!(cyan.get::<square_inch>(), 0.5, epsilon = 0.0001);
    assert_matches!(pages.next(), Some(Err(PageError { index: 3, source: PdfError::Page { index: 3, count: 1 } })));
    Ok(())
}

#[test]
fn ink_limits_are_applied_to_process_plates_without_reducing_black() -> Result<(), Failure> {
    let document = raw_pdf([b"1 1 1 1 k 0 0 200 100 re f"])?;
    let mut inks = Output::All.page(&document, 0, const { NonZero::new(72).unwrap() })?;
    let [before, after] = inks.limit(250.0)?;
    assert_eq!(before.pixels_over, 20_000);
    assert!(!after.exceeds_limit());
    let black = inks.plates.iter().find(|plate| plate.ink_name == "Black").ok_or(Location::caller())?;
    assert!(black.data.iter().all(|&sample| sample == u8::MAX));
    assert_eq!(inks.limit(250.0)?, [after; 2]);
    Ok(())
}

#[test]
fn limiting_a_run_keeps_the_initial_coverage_and_reports_only_the_changed_page() -> Result<(), Failure> {
    let document = raw_pdf([b"1 1 1 1 k 0 0 200 100 re f", b"1 0 0 0 k 0 0 200 100 re f"])?;
    let press = Output::Limited(as_const!(StrictlyPositiveFinite, f32, 250.0));
    let mut pages = press.pages(&document, 0..2, const { NonZero::new(72).unwrap() })?;
    let first = pages.next().ok_or(Location::caller())??;
    let second = pages.next().ok_or(Location::caller())??;
    let over = TacReport { limit_percent: 250.0, max_percent: 400.0, pixels_over: 20_000, pixels: 20_000 };
    assert_eq!(first.before_limit, Some(over));
    assert_eq!(second.before_limit, Some(TacReport { max_percent: 100.0, pixels_over: 0, ..over }));
    assert_eq!(Inks::new(&first, None).over_limit(250.0).count(), 0);
    let changes = [first, second].map(|sheet| sheet.warnings.into_iter().filter(|warning| warning.category == WarningCategory::ContentChanged).map(|warning| warning.page).collect::<Vec<_>>());
    assert_eq!(changes, [vec![Some(0)], vec![]]);
    Ok(())
}

#[rstest]
#[case::transparent(0.5, false, 2)]
#[case::opaque_overprint(1.0, true, 1)]
fn oversized_process_and_spot_plates_share_physical_coordinates(#[case] alpha: f32, #[case] profiled: bool, #[case] lanes: u64) -> Result<(), Failure> {
    let profile = profiled.then(cmyk_intent).transpose()?;
    let preview = Preview::new(&mixed_sheet(alpha, profile.as_ref())?)?;
    let dpi = const { NonZero::new(72).unwrap() };
    let page = Output::All.page(preview.as_ref(), 0, dpi)?;
    assert_eq!((page.size, page.plates.len()), (Size::new(1400.0, 1700.0), 8));
    let count = u64::from(page.grid.width) * u64::from(page.grid.height);
    let budget = DEFAULT_MAX_OUTPUT_PIXELS / page.plates.len() as u64 / lanes;
    assert!(count <= budget);
    assert!(count > budget / 2);
    let bottom = page.pixels_to_page * Point::new(f64::from(page.grid.width), f64::from(page.grid.height));
    let last = page.pixels_to_page * Point::new(f64::from(page.grid.width - 1), f64::from(page.grid.height - 1));
    assert!(page.size.to_rect().contains(last));
    assert!(bottom.x >= page.size.width);
    assert!(bottom.y >= page.size.height);
    let samples = Inks::new(&page, Some(&["Cyan", "Foil"]));
    let points = [Point::new(700.0, 425.0), Point::new(700.0, 1275.0)];
    assert_eq!(points.map(|point| samples.samples(point).map(Iterator::collect::<Vec<_>>)), [Some(vec![("Cyan", 255), ("Foil", 0)]), Some(vec![("Cyan", 0), ("Foil", 255)])]);
    let region = Rect::new(9.25, 1030.125, 140.5, 1120.75);
    let area = page.ink_areas(region).find(|(name, _)| *name == "Foil").ok_or(Location::caller())?.1;
    assert_abs_diff_eq!(area.get::<square_inch>(), region.area() / 72.0_f64.powi(2), epsilon = 1.0e-10);
    let foil = Output::Ink("Foil").page(preview.as_ref(), 0, dpi)?;
    assert_eq!(points.map(|point| foil.sample(point)?.next()), [Some(("Foil", 0)), Some(("Foil", 255))]);
    assert_eq!(foil.pixels_to_page * points[1], points[1]);
    Ok(())
}

#[test]
fn ink_runs_and_areas_keep_the_native_grid_even_on_fractional_paper() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [72.5, 73.5], [b"1 1 1 0 k 0 0 36 74 re f 40 0 36 74 re f"], |_, _| {})?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let page = Output::All.page(&document, 0, const { NonZero::new(72).unwrap() })?;
    let tint = |x| page.sample(Point::new(x, 0.5)).into_iter().flatten().find(|(key, _)| *key == "Cyan").map(|(_, tint)| tint);
    assert_eq!([35.9, 36.0, 40.0, 72.5].map(tint), [Some(255), Some(0), Some(255), None]);
    let cyan = |area| page.ink_areas(area).find(|(name, _)| *name == "Cyan").map(|(_, value)| value.get::<square_inch>());
    assert_abs_diff_eq!(cyan(Rect::new(0.25, 0.0, 38.0, 36.0)).ok_or(Location::caller())?, 35.75 * 36.0 / 72.0_f64.powi(2), epsilon = 1.0e-9);
    assert_eq!(cyan(Rect::new(190.0, 120.0, 201.0, 175.0)), Some(0.0));
    let inks = Inks::new(&page, Some(&["Magenta", "Cyan"]));
    assert_eq!(inks.over_limit(150.0).take(2).collect::<Vec<_>>(), [Rect::new(0.0, 0.0, 36.0, 1.0), Rect::new(40.0, 0.0, 72.5, 1.0)]);
    assert_eq!(inks.over_limit(200.0).count(), 0);
    Ok(())
}
