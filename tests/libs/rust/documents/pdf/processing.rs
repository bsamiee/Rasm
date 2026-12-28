use core::assert_matches;
use core::iter;
use core::panic::Location;
use std::sync::Arc;

use kurbo::{Affine, Line, Rect, Shape as _, Size};
use lopdf::{Object, dictionary, text_string};
use nonempty_collections::nev;
use rasm_drawing::pages::Layer;
use rasm_drawing::strokes::Pen;
use rasm_drawing::{Cmyk, Color, Element, LineworkError, Path, Visibility};
use rasm_pdf::authoring::author;
use rasm_pdf::layers::{Event, Session, groups};
use rasm_pdf::placement::Placement;
use rasm_pdf::prepress::processing::{self, Colorant, PlateMaking, Step, Structural, for_colorant};
use rasm_pdf::prepress::{Sheet, impose};
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, PdfError};
use typed_floats::as_const;

use crate::errors::Failure;
use crate::fixtures::{TOLERANCE, base_options, filled_layer, raster, simple_page};

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn authored_cutting_art_survives_sheet_placement_with_independent_visibility() -> Result<(), Failure> {
    let size = Size::new(100.0, 100.0);
    let bleed = filled_layer(Arc::from("Artwork"), [(Rect::new(5.0, 5.0, 95.0, 95.0), [0.1, 0.3, 0.2])])?;
    let contour = Layer {
        name: Arc::from("Découpe"),
        elements: vec![Element::Stroke {
            path: Path::try_new(Line::new((10.0, 50.0), (90.0, 50.0)).to_path(TOLERANCE.get())).map_err(LineworkError::from)?,
            pen: Pen {
                width: as_const!(PositiveFinite, 1.5),
                color: Color::Spot { name: Arc::from("Tool contour"), tint: u8::MAX, alternate: Cmyk { cyan: 0, magenta: u8::MAX, yellow: 0, black: 0 } },
                ..
            },
            linetype: None,
        }],
        print: Visibility::Hidden,
        ..
    };
    let source = author([simple_page(size, vec![bleed, contour])?], base_options()?)?;
    let (id, _) = groups(&source)?.into_iter().find(|(_, group)| group.name.as_ref() == "Découpe").ok_or(Location::caller())?;
    let step = Step::Structural(Structural::Cutting);
    let classified = processing::set(&source, [(id, Some(step.clone()))])?;
    assert!(classified.bytes().starts_with(source.bytes()));
    assert_eq!(processing::layers(&source)?.as_slice(), []);

    let output = impose(&nev![Sheet {
        size: Size::new(2.0 * size.width, size.height),
        placements: vec![
            Placement { source: (&classified, 0), .. },
            Placement { source: (&classified, 0), transform: Affine::translate((size.width, 0.0)), .. },
        ],
        ..
    }])?;
    let reread = processing::layers(&output)?;
    let [cut] = reread.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(cut.step, step);
    assert_eq!(cut.group.name.as_ref(), "Découpe");
    assert_eq!((cut.group.view, cut.group.print), (Visibility::Visible, Visibility::Hidden));
    let session = Session::new(&output)?.ok_or(Location::caller())?;
    let shown = session.preview(Event::View)?;
    let hidden = session.preview(Event::Print)?;
    assert_eq!(processing::layers(&hidden)?.first().ok_or(Location::caller())?.step, step);

    let raster = raster(72.0)?;
    let screen = Renderer::new(&shown, &raster)?.render(0, None)?.image;
    let print = Renderer::new(&hidden, &raster)?.render(0, None)?.image;
    [50, 150].into_iter().for_each(|x| {
        assert_ne!(screen.get_pixel(x, 50), print.get_pixel(x, 50));
        assert_eq!(screen.get_pixel(x, 40), print.get_pixel(x, 40));
    });
    Ok(())
}

#[test]
fn native_metadata_edit_preserves_private_fields_and_other_layer_state() -> Result<(), Failure> {
    let source = artwork(["Window", "Guide"])?;
    let groups = groups(&source)?;
    let [(window, _), (guide, _)] = groups.as_array::<2>().ok_or(Location::caller())?;
    let (source, ()) = source.revise(|prior, delta| {
        let kind = delta.try_add_object(Object::Name(b"Example_Film\x80".to_vec()))?;
        let vendor = delta.try_add_object(dictionary! {
            "GTS_ProcStepsGroup" => Object::Name(b"Example_Finish".to_vec()),
            "GTS_ProcStepsType" => kind,
            "GTS_ProcStepsColorant" => Object::Name(b"Default".to_vec()),
            "Example_Field" => text_string("retain")
        })?;
        let ordinary = Object::Dictionary(dictionary! { "Example_Ordinary" => true });
        iter::zip([*window, *guide], [Object::Reference(vendor), ordinary]).try_for_each(|(id, metadata)| {
            let mut layer = prior.get_dictionary(id)?.clone();
            layer.set(b"GTS_Metadata", metadata);
            delta.set_object(id, layer);
            Ok(())
        })
    })?;
    let entries = processing::layers(&source)?;
    let [known] = entries.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(&known.step, &Step::Extension {
        group: b"Example_Finish".to_vec(),
        kind: Some(b"Example_Film\x80".to_vec()),
        colorant: Some(Colorant::default())
    });
    assert_eq!(processing::set(&source, [(*window, Some(known.step.clone()))])?.bytes(), source.bytes());

    let reclassified = processing::set(&source, [(*window, Some(Step::Primer))])?;
    let classified = processing::layers(&reclassified)?;
    assert_eq!(classified.first().ok_or(Location::caller())?.step, Step::Primer);
    let reparsed = lopdf::Document::load_mem(reclassified.bytes())?;
    let expected = dictionary! {
        "GTS_ProcStepsGroup" => Object::Name(b"Primer".to_vec()),
        "Example_Field" => text_string("retain")
    };
    assert_eq!(reparsed.get_dictionary(*window)?.get_deref(b"GTS_Metadata", &reparsed)?.as_dict()?, &expected);
    assert_eq!(reparsed.get_dictionary(*guide)?, source.structure()?.get_dictionary(*guide)?);
    assert_eq!(processing::set(&reclassified, [(*window, Some(Step::Primer))])?.bytes(), reclassified.bytes());

    let removed = processing::set(&reclassified, [(*window, None)])?;
    assert_eq!(processing::layers(&removed)?.as_slice(), []);
    let graph = removed.structure()?;
    assert_eq!(graph.get_dictionary(*window)?.get_deref(b"GTS_Metadata", graph)?.as_dict()?, &dictionary! { "Example_Field" => text_string("retain") });
    assert_matches!(processing::set(&removed, [((u32::MAX, 0), Some(Step::White))]), Err(PdfError::Group((u32::MAX, 0))));
    Ok(())
}

#[test]
fn named_plate_replaces_only_the_matching_kind_of_default() -> Result<(), Failure> {
    let source = artwork(["Trim any", "Trim Cyan", "Trim Varnish", "Bleed any", "Ink layer"])?;
    let state = groups(&source)?;
    let [ordinary, cyan, varnish, bleed, ink] = state.as_array::<5>().ok_or(Location::caller())?;
    let applies = |kind, colorant| Some(Step::PlateMaking { kind, colorant });
    let output = processing::set(&source, [
        (ordinary.0, applies(PlateMaking::Cutting, Colorant::default())),
        (cyan.0, applies(PlateMaking::Cutting, Colorant::try_from(b"Cyan".as_slice())?)),
        (varnish.0, applies(PlateMaking::Cutting, Colorant::try_from(b"Varnish".as_slice())?)),
        (bleed.0, applies(PlateMaking::Bleed, Colorant::default())),
        (ink.0, Some(Step::White)),
    ])?;
    let steps = processing::layers(&output)?;
    let selected = |colorant: &str| for_colorant(&steps, colorant).map(|layer| layer.id).collect::<Vec<_>>();
    assert_eq!(selected("Cyan"), [cyan.0, bleed.0, ink.0]);
    assert_eq!(selected("Black"), [ordinary.0, bleed.0, ink.0]);
    assert_eq!(selected("Varnish"), [varnish.0, bleed.0, ink.0]);
    assert_matches!(Colorant::try_from(b"All".as_slice()), Err(PdfError::ProcessingColorant(name)) if name == b"All");
    Ok(())
}

// --- [FIXTURES] -------------------------------------------------------------------------

fn artwork<const N: usize>(names: [&str; N]) -> Result<Document, Failure> {
    let bounds = Rect::new(5.0, 5.0, 70.0, 70.0);
    let layers = names.into_iter().map(|name| filled_layer(Arc::from(name), [(bounds, [0.1, 0.3, 0.2])])).collect::<Result<Vec<_>, _>>()?;
    Ok(author([simple_page(Size::new(80.0, 80.0), layers)?], base_options()?)?)
}
