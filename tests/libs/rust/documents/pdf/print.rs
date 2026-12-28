use core::num::NonZero;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::{Point, Rect};
use pdf_writer::{Content, Name, Pdf, Ref, TextStr};
use rasm_drawing::Visibility;
use rasm_pdf::Document;
use rasm_pdf::layers::Session;
use rasm_pdf::prepress::preview::Preview;
use rasm_pdf::prepress::separations::Separations;
use rasm_pdf::proofs::Renderer;
use rstest::rstest;
use uom::si::area::square_inch;

use crate::errors::Failure;
use crate::fixtures::{raster, raw_pages};

// --- [FIXTURES] -------------------------------------------------------------------------

fn sheet(print_only_variants: bool) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let spots = [
        (Name(b"Foil"), "Variant", Name(b"OFF"), 0.5, [48.25, 35.5, 8.0, 6.0]),
        (Name(b"Varnish"), "Variant", Name(b"ON"), 0.5, [28.25, 24.5, 10.0, 8.0]),
        (Name(b"Cut"), "Finishing", Name(b"OFF"), 1.0, [12.0, 24.5, 4.25, 8.0]),
    ];
    let mut painted = Content::new();
    let entries = spots.map(|(ink, label, print, tint, [left, bottom, width, height])| {
        let [group, color] = [ids.bump(), ids.bump()];
        pdf.indirect(group)
            .dict()
            .pair(Name(b"Type"), Name(b"OCG"))
            .pair(Name(b"Name"), TextStr(label))
            .insert(Name(b"Usage"))
            .dict()
            .insert(Name(b"Print"))
            .dict()
            .pair(Name(b"PrintState"), print);
        let mut separation = pdf.color_space(color).separation(ink);
        separation.alternate_color_space().device_rgb();
        separation.tint_exponential().domain([0.0, 1.0]).c0([1.0; 3]).c1([1.0, 0.0, 0.0]).n(1.0);
        painted.save_state().begin_marked_content_with_properties(Name(b"OC")).properties_named(ink);
        painted.set_fill_color_space(ink).set_fill_color([tint]).rect(left, bottom, width, height).fill_nonzero().end_marked_content().restore_state();
        (ink, group, color)
    });
    let [(_, foil, _), (_, varnish, _), (_, cut, _)] = entries;
    let contents = painted.finish();
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [72.0, 50.0], [contents.as_slice()], |_, page| {
        page.crop_box(pdf_writer::Rect::new(14.0, 23.0, 64.25, 45.5))
            .rotate(270)
            .pair(Name(b"UserUnit"), 2.0);
        let mut resources = page.resources();
        resources.insert(Name(b"Properties")).dict().pairs(entries.map(|(ink, group, _)| (ink, group)));
        resources.color_spaces().pairs(entries.map(|(ink, _, color)| (ink, color)));
    })?;
    let [catalog, properties] = [ids.bump(), ids.bump()];
    {
        let mut optional = pdf.indirect(properties).dict();
        optional.insert(Name(b"OCGs")).array().items([foil, varnish, cut]);
        let mut configuration = optional.insert(Name(b"D")).dict();
        configuration.pair(Name(b"BaseState"), Name(b"ON"));
        configuration.insert(Name(b"OFF")).array().items([varnish, cut]);
        let mut rules = configuration.insert(Name(b"AS")).array();
        let mut print = rules.push().dict();
        print.pair(Name(b"Event"), Name(b"Print")).insert(Name(b"Category")).array().item(Name(b"Print"));
        print_only_variants.then(|| {
            print.insert(Name(b"OCGs")).array().items([foil, varnish]);
        });
    }
    pdf.catalog(catalog).pages(tree).version(1, 7).pair(Name(b"OCProperties"), properties);
    Document::new(pdf.finish(), None).map_err(Failure::from)
}

fn ink(page: &Separations, point: Point, name: &str) -> u8 {
    page.sample(point).into_iter().flatten().find_map(|(found, tint)| (name == found).then_some(tint)).unwrap_or_default()
}

// --- [TESTS] ----------------------------------------------------------------------------

#[rstest]
#[case::all_groups(false, 0)]
#[case::listed_groups(true, u8::MAX)]
fn printing_uses_spot_identity_for_equal_layer_names_and_preserves_the_session(#[case] print_only_variants: bool, #[case] cut_tint: u8) -> Result<(), Failure> {
    let document = sheet(print_only_variants)?;
    let dpi = NonZero::new(72).ok_or(Location::caller())?;
    let settings = raster(f64::from(dpi.get()))?;
    let view = Renderer::new(&document, &settings)?.render(0, None)?;
    let mut session = Session::new(&document)?.ok_or(Location::caller())?;
    let [foil, varnish, cut] = session.inventory.groups.as_array::<3>().ok_or(Location::caller())?;
    assert_eq!(foil.name, varnish.name);
    assert_ne!(foil.id, varnish.id);
    let groups = [foil.id, varnish.id, cut.id];
    session.show(groups[2], Visibility::Visible)?;
    let preview = Preview::from_session(&session)?;
    let print = preview.renderer(&settings)?.render(0, None)?;
    let plates = preview.plates([0], dpi)?.next().ok_or(Location::caller())??;
    let [foil_center, varnish_center] = [Point::new(12.5, 23.5), Point::new(34.5, 61.5)];
    assert_eq!(view.image.dimensions(), (45, 101));
    assert_eq!(print.image.dimensions(), view.image.dimensions());
    assert_eq!(view.image.get_pixel(34, 61).0, [255; 4]);
    assert_eq!(print.image.get_pixel(12, 23).0, [255; 4]);
    assert_ne!(print.image.get_pixel(34, 61).0, [255; 4]);
    assert_eq!(print.image.get_pixel(34, 61), view.image.get_pixel(12, 23));
    assert_eq!(ink(&plates, foil_center, "Foil"), 0);
    assert_eq!(ink(&plates, foil_center, "Varnish"), 0);
    assert_eq!(ink(&plates, varnish_center, "Foil"), 0);
    let varnish = ink(&plates, varnish_center, "Varnish");
    assert_eq!(varnish, u8::MAX.div_ceil(2));
    assert_eq!(ink(&preview.plate(0, "Varnish", dpi)?, varnish_center, "Varnish"), varnish);
    assert_eq!(ink(&plates, Point::new(32.25, 98.25), "Cut"), cut_tint);
    let cropped = plates.ink_areas(Rect::new(29.0, 100.25, 37.0, 101.25))
        .find(|(name, _)| *name == "Cut")
        .map_or(0.0, |(_, area)| area.get::<square_inch>() * 72.0_f64.powi(2));
    assert_abs_diff_eq!(cropped, 8.0 * 0.25 * f64::from(cut_tint) / f64::from(u8::MAX), epsilon = 1.0e-9);
    assert_eq!(groups.map(|id| session.visibility(id)), [Some(Visibility::Visible), Some(Visibility::Hidden), Some(Visibility::Visible)]);
    Ok(())
}

#[rstest]
#[case::one_sample_per_point(72)]
#[case::two_samples_per_point(144)]
fn printing_samples_keep_physical_pitch_at_a_fractional_extent(#[case] dpi: u32) -> Result<(), Failure> {
    let document = sheet(false)?;
    let preview = Preview::new(&document)?;
    let page = preview.plates([0], NonZero::new(dpi).ok_or(Location::caller())?)?.next().ok_or(Location::caller())??;
    let pitch = 72.0 / f64::from(dpi);
    assert_eq!(page.pixels_to_page * Point::new(4.0, 7.0), Point::new(4.0 * pitch, 7.0 * pitch));
    let tint = ink(&page, Point::new(32.25, 53.25), "Varnish");
    assert_eq!(tint, u8::MAX.div_ceil(2));
    assert_eq!(ink(&page, Point::new(32.25, 51.99), "Varnish"), 0);
    assert_eq!(ink(&page, Point::new(32.25, 52.01), "Varnish"), tint);
    assert!(page.sample(Point::new(32.25, 100.49)).is_some());
    assert!(page.sample(Point::new(32.25, 100.51)).is_none());
    let area = page.ink_areas(Rect::new(29.0, 51.75, 37.0, 52.25)).find(|(name, _)| *name == "Varnish").ok_or(Location::caller())?.1;
    let covered_square_points = 8.0 * 0.25 * f64::from(tint) / f64::from(u8::MAX);
    assert_abs_diff_eq!(area.get::<square_inch>() * 72.0_f64.powi(2), covered_square_points, epsilon = 1.0e-9);
    Ok(())
}
