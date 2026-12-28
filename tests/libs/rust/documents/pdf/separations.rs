use core::num::NonZero;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::{Point, Rect};
use pdf_writer::{Pdf, Ref};
use rasm_pdf::Document;
use rasm_pdf::prepress::preview::Inks;
use rasm_pdf::prepress::separations::plates;
use uom::si::area::square_inch;

use crate::errors::Failure;
use crate::fixtures::{raw_pages, raw_pdf};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn region_ink_area_tracks_fractional_pixels_independent_of_resolution() -> Result<(), Failure> {
    let document = raw_pdf([b"1 0 0 0 k 0 28 72 72 re f"])?;
    [72, 144].into_iter().try_for_each(|dpi| {
        let mut pages = plates(&document, [0, 3], NonZero::new(dpi).ok_or(Location::caller())?)?;
        let page = pages.next().ok_or(Location::caller())??;
        let cyan = page.ink_areas(Rect::new(0.25, -1., 36.25, 73.)).find(|(name, _)| *name == "Cyan").ok_or(Location::caller())?.1;
        assert_abs_diff_eq!(cyan.get::<square_inch>(), 0.5, epsilon = 0.0001);
        assert!(pages.next().is_some_and(|page| page.is_err_and(|error| error.index == 3)));
        Ok(())
    })
}

#[test]
fn ink_limits_are_applied_to_process_plates_without_reducing_black() -> Result<(), Failure> {
    let document = raw_pdf([b"1 1 1 1 k 0 0 200 100 re f"])?;
    let mut inks = plates(&document, [0], NonZero::new(72).ok_or(Location::caller())?)?.next().ok_or(Location::caller())??;
    let [before, after] = inks.limit(250.)?;
    assert_eq!(before.pixels_over, 20_000);
    assert!(!after.exceeds_limit());
    let black = inks.plates.iter().find(|plate| plate.ink_name == "Black").ok_or(Location::caller())?;
    assert!(black.data.iter().all(|sample| *sample == u8::MAX));
    Ok(())
}

#[test]
fn ink_runs_and_areas_keep_the_native_grid_even_on_fractional_paper() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [72.5, 73.5], [b"1 1 1 0 k 0 0 36 74 re f 40 0 36 74 re f"], |_, _| {})?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let page = plates(&document, [0], NonZero::new(72).ok_or(Location::caller())?)?.next().ok_or(Location::caller())??;
    let tint = |x| page.sample(Point::new(x, 0.5)).into_iter().flatten().find(|(key, _)| *key == "Cyan").map(|(_, tint)| tint);
    assert_eq!([35.9, 36., 40., 72.5].map(tint), [Some(255), Some(0), Some(255), None]);
    let cyan = |area| page.ink_areas(area).find(|(name, _)| *name == "Cyan").map(|(_, value)| value.get::<square_inch>());
    assert_abs_diff_eq!(cyan(Rect::new(0.25, 0., 38., 36.)).ok_or(Location::caller())?, 35.75 * 36. / 72_f64.powi(2), epsilon = 1e-9);
    assert_eq!(cyan(Rect::new(190., 120., 201., 175.)), Some(0.));
    let inks = Inks::new(&page, Some(&["Magenta", "Cyan"]));
    assert_eq!(inks.over_limit(150.).take(2).collect::<Vec<_>>(), [Rect::new(0., 0., 36., 1.), Rect::new(40., 0., 72.5, 1.)]);
    assert_eq!(inks.over_limit(200.).count(), 0);
    Ok(())
}
