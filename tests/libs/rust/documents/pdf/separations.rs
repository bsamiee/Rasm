use core::num::NonZero;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::Rect;
use pdf_oxide::rendering::{limit_total_area_coverage, tac_report};
use rasm_pdf::prepress::separations::plates;
use uom::si::area::square_inch;

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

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
    let mut inks = plates(&document, [0], NonZero::new(72).ok_or(Location::caller())?)?.next().ok_or(Location::caller())??.plates;
    let report = tac_report(&inks, 250., false)?;
    assert_eq!(report.pixels_over, 20_000);
    limit_total_area_coverage(&mut inks, 250.)?;
    assert!(!tac_report(&inks, 250., false)?.exceeds_limit());
    let black = inks.iter().find(|plate| plate.ink_name == "Black").ok_or(Location::caller())?;
    assert!(black.data.iter().all(|sample| *sample == u8::MAX));
    Ok(())
}
