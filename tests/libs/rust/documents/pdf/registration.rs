use core::panic::Location;

use kurbo::{Affine, Point, Rect};
use pdf_writer::writers::Page;
use pdf_writer::{Pdf, Ref};
use pixel_diff::{DiffOptions, PixelRect};
use rasm_pdf::proofs::overlay::Registration;
use rasm_pdf::proofs::{Comparison, differences};
use rasm_pdf::{Document, frame};

use crate::errors::Failure;
use crate::fixtures::{raster, raw_pages};

// --- [FIXTURES] ------------------------------------------------------------------------

fn sheet(size: [f32; 2], stream: &[u8], mut configure: impl FnMut(&mut Page<'_>)) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, size, [stream], |_, page| configure(page))?;
    pdf.catalog(ids.bump()).pages(tree);
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn registered_difference_clips_source_crop_and_projects_masks_and_changes_to_each_page() -> Result<(), Failure> {
    let before = sheet([200.0; 2], b"0 g 20 125 20 40 re f", |_| {})?;
    let after = sheet([120.0, 100.0], b"0 g 80 35 10 20 re f 30 40 5 5 re f 4 38 4 4 re f", |page| {
        page.crop_box(pdf_writer::Rect::new(10.0, 20.0, 110.0, 80.0)).rotate(90).user_unit(2.0);
    })?;
    let registration = Registration {
        pages: [0; 2],
        transforms: [Affine::IDENTITY, Affine::new([0.0, 1.0, -1.0, 0.0, 180.0, 5.0])],
        area: Some(Rect::new(13.0, 23.0, 196.0, 96.0)),
    };
    let comparison = Comparison { registration, ignored: &[Rect::new(130.0, 45.0, 132.0, 55.0)] };
    let options = DiffOptions {
        threshold: 0.0,
        cluster_distance: Some(1),
        ignore_regions: vec![PixelRect::new(236, 44, 6, 20)],
        ..DiffOptions::default()
    };
    let raster = raster(144.0)?;
    let result = differences([&before, &after], [comparison], &raster, &options)?.next().ok_or(Location::caller())??;
    assert_eq!(result.page_bounds, [Rect::new(0.0, 0.0, 200.0, 200.0), Rect::new(-20.0, 5.0, 180.0, 125.0)]);
    assert_eq!(result.pixels_to_comparison * Point::ORIGIN, Point::new(13.0, 23.0));
    assert_eq!((result.pixels.ignored_pixels, result.pixels.diff_pixels), (160, 240));
    assert_eq!(result.regions().collect::<Vec<_>>(), [Rect::new(134.0, 45.0, 140.0, 55.0)]);

    let quads = result.page_regions().collect::<Vec<_>>();
    let &[[before_quad, after_quad]] = quads.as_slice().as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(before_quad, [(134.0, 45.0), (140.0, 45.0), (140.0, 55.0), (134.0, 55.0)].map(Point::from));
    assert_eq!(after_quad, [(40.0, 46.0), (40.0, 40.0), (50.0, 40.0), (50.0, 46.0)].map(Point::from));
    let pdf_space = frame(after.page(0)?).0.inverse();
    assert_eq!(after_quad.map(|point| pdf_space * point), [(33.0, 40.0), (30.0, 40.0), (30.0, 45.0), (33.0, 45.0)].map(Point::from));
    Ok(())
}
