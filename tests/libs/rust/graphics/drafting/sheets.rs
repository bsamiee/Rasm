use core::num::NonZero;
use core::panic::Location;
use core::{assert_matches, iter};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use enum_map::enum_map;
use indexmap::IndexMap;
use itertools::{Either, Itertools as _};
use kurbo::{Affine, Line, ParamCurve as _, Point, Rect, Shape as _, Size};
use linesweeper::FillRule;
use rasm_drafting::sheets::{Fit, Layer, Mention, Reference, Set, Sheet, Usage, Viewport, compose, raster};
use rasm_drafting::symbols::{Base, Instance};
use rasm_drafting::text::{Label, Note};
use rasm_drafting::{Annotation, DraftingError, Lookup, draw};
use rasm_drawing::pages::{self, Destination, Scale};
use rasm_drawing::regions::Region;
use rasm_drawing::{Element, Path, Placement, Resolution, ResolutionError, Visibility};
use rasm_testing::PNG_1X1;
use rstest::rstest;
use strict_num::NormalizedF64;
use uom::si::f64::LinearNumberDensity;
use uom::si::linear_number_density::per_millimeter;

use crate::errors::Failure;
use crate::{Drafting, default_style, fill_region, glyph_texts, stroke_path};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_wiped(elements: &[Element], y: f64, expected: &[(f64, f64)]) {
    fn line_intervals(elements: &[Element], y: f64) -> Vec<(f64, f64)> {
        elements
            .iter()
            .flat_map(|element| match element {
                Element::Stroke { path, .. } => Either::Left(path.segments().filter_map(move |segment| {
                    let (start, end) = (segment.start(), segment.end());
                    ((start.y - y).abs() < 1.0e-6 && (end.y - y).abs() < 1.0e-6).then_some((start.x.min(end.x), start.x.max(end.x)))
                })),
                Element::Clip { elements: nested, .. } => Either::Right(line_intervals(nested, y).into_iter()),
                Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => Either::Right(Vec::new().into_iter()),
            })
            .collect()
    }
    let got = line_intervals(elements, y).into_iter().sorted_by(|left, right| left.0.total_cmp(&right.0));
    assert_eq!(got.len(), expected.len(), "line y={y}, got {got:?}, expected {expected:?}");
    iter::zip(got, expected).for_each(|((low, high), &(want_low, want_high))| {
        assert_abs_diff_eq!(low, want_low, epsilon = 1.0e-3);
        assert_abs_diff_eq!(high, want_high, epsilon = 1.0e-3);
    });
}

#[rstest]
#[case::contain(Ok(Fit::Contain(Rect::new(0.0, 0.0, 20.0, 10.0))), [5.0, 0.0, 15.0, 10.0])]
#[case::density(
    Resolution::try_new(LinearNumberDensity::new::<per_millimeter>(0.5)).map(|density| Fit::Density { origin: Point::new(5.0, 6.0), density }),
    [5.0, 6.0, 7.0, 8.0],
)]
fn raster_placement_matches_the_fit_bounds(#[case] fit: Result<Fit, ResolutionError>, #[case] expected: [f64; 4]) -> Result<(), Failure> {
    let style = default_style()?;
    let png = Arc::<[u8]>::from(PNG_1X1);
    let placement = match raster(png, fit?, style.unit, NormalizedF64::ONE)? {
        Element::Placed { placement, .. } => Ok(placement),
        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Stroke { .. } | Element::Clip { .. } => Err(Failure::Missing(Location::caller())),
    }?;
    let Rect { x0, y0, x1, y1 } = placement.transform_rect_bbox(Rect::new(0.0, 0.0, 1.0, 1.0));
    assert_abs_diff_eq!([x0, y0, x1, y1], expected, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn raster_refuses_corrupt_image_bytes() -> Result<(), Failure> {
    let corrupt = raster(Arc::from(b"not-an-image".as_slice()), Fit::Contain(Rect::new(0.0, 0.0, 10.0, 10.0)), default_style()?.unit, NormalizedF64::ONE);
    assert_matches!(corrupt, Err(DraftingError::Image(_)));
    Ok(())
}

#[test]
fn sheet_set_validates_duplicate_viewports_unknown_layers_and_unknown_references() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let style = Arc::new(drafting.style.clone());
    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><text id="n" x="1" y="8" font-family="Libertinus Serif" font-size="6" fill="#000">0</text></svg>"##;
    let marker = Arc::new(drafting.define(svg, &Base::Center)?);
    let one = NonZero::<u32>::MIN;
    let vp = Viewport { placement: Placement::default(), scale: Scale { paper: one, model: one }, .. };

    let layers = IndexMap::from([(Arc::from("base"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Visible })]);
    let sheets = IndexMap::from([
        (Arc::from("A101"), Sheet { size: Size::new(200.0, 100.0), style: style.clone(), viewports: IndexMap::from([(Arc::from("plan"), vp.clone())]), .. }),
        (Arc::from("A102"), Sheet {
            size: Size::new(200.0, 100.0),
            style,
            viewports: IndexMap::from([(Arc::from("plan"), vp)]),
            layers: BTreeMap::from([(Arc::from("ghost"), Layer {
                references: vec![Reference {
                    view: Arc::from("missing_view"),
                    marker: Instance { definition: marker, at: Point::ORIGIN, .. },
                    mentions: enum_map! { Mention::Number => Some(Arc::from("n")), Mention::Sheet => None },
                }],
                ..
            })]),
            ..
        }),
    ]);
    let errors = Set::new(layers, sheets).err().ok_or(Location::caller())?;
    assert_eq!(errors.len().get(), 3, "all three independent set defects: {errors:?}");
    assert!(errors.iter().any(|err| matches!(err, DraftingError::Duplicate { name, sheets: owners } if name.as_ref() == "plan" && owners[0].as_ref() == "A101" && owners[1].as_ref() == "A102")));
    assert!(errors.iter().any(|err| matches!(err, DraftingError::Within { source: DraftingError::Unknown { lookup: Lookup::Layer, name }, .. } if name.as_ref() == "ghost")));
    assert!(errors.iter().any(|err| matches!(err, DraftingError::Within { source: DraftingError::Unknown { lookup: Lookup::Viewport, name }, .. } if name.as_ref() == "missing_view")));
    Ok(())
}

#[rstest]
#[case::both_print(Visibility::Visible, Visibility::Visible, &[Usage::Print, Usage::View])]
#[case::print_only(Visibility::Visible, Visibility::Hidden, &[Usage::Print])]
#[case::view_only(Visibility::Hidden, Visibility::Visible, &[Usage::View])]
#[stacksafe::stacksafe]
fn compose_resolves_cross_sheet_references_and_wipes_model_behind_visible_annotations_only(#[case] print: Visibility, #[case] view: Visibility, #[case] usages: &[Usage]) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let style = Arc::new(drafting.style.clone());
    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12">
        <circle cx="6" cy="6" r="5" fill="#ffffff" stroke="#000000" stroke-width="0.5"/>
        <text id="num" x="6" y="5" text-anchor="middle" font-family="Libertinus Serif" font-size="4" fill="#000">0</text>
        <text id="sht" x="6" y="10" text-anchor="middle" font-family="Libertinus Serif" font-size="4" fill="#000">S</text>
    </svg>"##;
    let marker = Arc::new(drafting.define(svg, &Base::Center)?);
    let one = NonZero::<u32>::MIN;

    let layers = IndexMap::from([
        (Arc::from("model"), enum_map! { Usage::Print => print, Usage::View => view }),
        (Arc::from("notes"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Visible }),
        (Arc::from("hidden_notes"), enum_map! { Usage::Print => Visibility::Hidden, Usage::View => Visibility::Hidden }),
        (Arc::from("non_printing"), enum_map! { Usage::Print => Visibility::Hidden, Usage::View => Visibility::Visible }),
        (Arc::from("print_only"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Hidden }),
        (Arc::from("model (Print)"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Hidden }),
    ]);

    let walls = [20.0, 50.0, 80.0, 95.0]
        .try_map(|y| Path::try_new(Line::new((0.0, y), (40.0, y)).to_path(style.tolerance.get())).map(|path| Element::Stroke { path, pen: style.pen.clone(), linetype: None }))?;
    let note = |y: f64, content: &str| Annotation::Note(Note { at: Point::new(20.0, y), label: Label { content: Arc::from(content), .. }, .. });
    let visible = note(20.0, "WIPE");
    let hidden = note(50.0, "SECRET");
    let view_only = note(80.0, "NOPLOT");
    let print_only = note(95.0, "PLOT");
    let print_only_mask = drafting.draw([&print_only])?.mask.bounding_box();
    let visible_mask = drafting.draw([&visible])?.mask.bounding_box();
    let view_only_mask = drafting.draw([&view_only])?.mask.bounding_box();
    [(visible_mask, 20.0), (view_only_mask, 80.0), (print_only_mask, 95.0)].into_iter().for_each(|(mask, y)| {
        assert!(mask.x0 > 0.0 && mask.x1 < 40.0 && mask.y0 < y && mask.y1 > y, "mask {mask:?} crosses line at y={y}");
    });

    let sheet_1 = Sheet {
        size: Size::new(200.0, 120.0),
        style: style.clone(),
        viewports: IndexMap::from([(Arc::from("plan"), Viewport {
            placement: Placement::default(),
            scale: Scale { paper: one, model: one },
            boundary: Some(Region::new(Rect::new(0.0, 0.0, 100.0, 100.0), FillRule::NonZero, style.tolerance)?),
            layers: BTreeMap::from([
                (Arc::from("model"), Layer { elements: Vec::from(walls), .. }),
                (Arc::from("notes"), Layer {
                    annotations: vec![visible],
                    references: vec![Reference {
                        view: Arc::from("detail"),
                        marker: Instance { definition: marker, at: Point::new(80.0, 20.0), .. },
                        mentions: enum_map! { Mention::Number => Some(Arc::from("num")), Mention::Sheet => Some(Arc::from("sht")) },
                    }],
                    ..
                }),
                (Arc::from("hidden_notes"), Layer { annotations: vec![hidden], .. }),
                (Arc::from("non_printing"), Layer { annotations: vec![view_only], .. }),
                (Arc::from("print_only"), Layer { annotations: vec![print_only], .. }),
            ]),
        })]),
        ..
    };

    let sheet_2 = Sheet {
        size: Size::new(200.0, 120.0),
        style,
        viewports: IndexMap::from([(Arc::from("detail"), Viewport { placement: Placement::default(), scale: Scale { paper: one, model: one }, .. })]),
        ..
    };

    let set = Set::new(layers, IndexMap::from([(Arc::from("A101"), sheet_1), (Arc::from("A201"), sheet_2)]))?;
    let pages = compose(&mut drafting.typesetter, set)?;
    assert_eq!(pages.len(), 2);

    let model = &pages[0].viewports[0].layers;
    assert_eq!(model.len(), usages.len(), "model split across visibly different usages");
    let names = model.iter().map(|layer| layer.name.as_ref()).collect::<BTreeSet<_>>();
    assert_eq!(names.len(), model.len(), "DWG layer names must be distinct");
    assert!(!names.contains("model (Print)"), "generated usage names must not collide with declared layer names");
    let view_intervals = [(0.0, view_only_mask.x0), (view_only_mask.x1, 40.0)];
    let print_intervals = [(0.0, print_only_mask.x0), (print_only_mask.x1, 40.0)];
    usages.iter().try_for_each(|&usage| {
        let [model_layer] = model
            .iter()
            .filter(|layer| match usage {
                Usage::Print => layer.print == Visibility::Visible,
                Usage::View => layer.view == Visibility::Visible,
            })
            .collect_array()
            .ok_or(Location::caller())?;
        let intact = [(0.0, 40.0)];
        let (expected_visibility, expected_view_intervals, expected_print_intervals) = match usage {
            Usage::Print => ((Visibility::Visible, Visibility::Hidden), intact.as_slice(), print_intervals.as_slice()),
            Usage::View => ((Visibility::Hidden, Visibility::Visible), view_intervals.as_slice(), intact.as_slice()),
        };
        assert_eq!((model_layer.print, model_layer.view), expected_visibility);
        assert_wiped(&model_layer.elements, 20.0, &[(0.0, visible_mask.x0), (visible_mask.x1, 40.0)]);
        assert_wiped(&model_layer.elements, 50.0, &[(0.0, 40.0)]);
        assert_wiped(&model_layer.elements, 80.0, expected_view_intervals);
        assert_wiped(&model_layer.elements, 95.0, expected_print_intervals);
        Ok::<_, Failure>(())
    })?;

    let [link] = pages[0].links.as_array().ok_or(Location::caller())?;
    assert_matches!(link.destination, Destination::Page { index: 1, area: None });

    let notes_layer = pages[0].layers.iter().find(|layer| layer.name.as_ref() == "notes").ok_or(Location::caller())?;
    let note_texts = notes_layer
        .elements
        .iter()
        .flat_map(|element| {
            glyph_texts(match element {
                Element::Clip { elements: inner, .. } => inner,
                Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => core::slice::from_ref(element),
            })
        })
        .sorted_unstable()
        .collect::<Vec<_>>();
    assert_eq!(note_texts, ["1", "A201", "WIPE"]);
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn wipeout_is_rebased_to_model_space_and_does_not_leak_between_viewports() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let style = Arc::new(drafting.style.clone());
    let accuracy = style.tolerance;
    let model = Element::Stroke { path: Path::try_new(Line::new((0.0, 20.0), (80.0, 20.0)).to_path(accuracy.get()))?, pen: style.pen.clone(), linetype: None };
    let note = Annotation::Note(Note { at: Point::new(40.0, 20.0), label: Label { content: Arc::from("SCALE"), .. }, .. });
    let placement = Placement::try_new(Affine::translate((10.0, 5.0)))?;
    let scaled = Placement::try_new(*placement * Affine::scale(0.5))?;
    let mask = draw(&mut drafting.typesetter, &style, scaled, [&note])?.mask.bounding_box();
    let declared = IndexMap::from([(Arc::from("model"), enum_map! { _ => Visibility::Visible }), (Arc::from("notes"), enum_map! { _ => Visibility::Visible })]);
    let sheet = Sheet {
        size: Size::new(200.0, 100.0),
        style,
        viewports: IndexMap::from([
            (Arc::from("half"), Viewport {
                placement,
                scale: Scale { paper: NonZero::<u32>::MIN, model: const { NonZero::new(2).unwrap() } },
                layers: BTreeMap::from([(Arc::from("model"), Layer { elements: vec![model.clone()], .. }), (Arc::from("notes"), Layer { annotations: vec![note], .. })]),
                ..
            }),
            (Arc::from("full"), Viewport {
                placement: Placement::default(),
                scale: Scale { paper: NonZero::<u32>::MIN, model: NonZero::<u32>::MIN },
                layers: BTreeMap::from([(Arc::from("model"), Layer { elements: vec![model], .. })]),
                ..
            }),
        ]),
        ..
    };
    let pages = compose(&mut drafting.typesetter, Set::new(declared, IndexMap::from([(Arc::from("A"), sheet)]))?)?;
    let [page] = pages.as_array().ok_or(Location::caller())?;
    let [half, full] = page.viewports.as_array().ok_or(Location::caller())?;
    let [half_model] = half.layers.as_array().ok_or(Location::caller())?;
    let [full_model] = full.layers.as_array().ok_or(Location::caller())?;
    assert_eq!((half_model.name.as_ref(), full_model.name.as_ref()), ("model", "model"));
    assert_eq!((half_model.print, half_model.view), (Visibility::Visible, Visibility::Visible));
    assert_wiped(&half_model.elements, 20.0, &[(0.0, 2.0 * (mask.x0 - 10.0)), (2.0 * (mask.x1 - 10.0), 80.0)]);
    assert_wiped(&full_model.elements, 20.0, &[(0.0, 80.0)]);
    let viewport_elements = page.viewports.iter().map(|viewport| pages::paper(viewport.clone())).collect::<Result<Vec<_>, _>>()?;
    let model_paths = viewport_elements.iter().flatten().flat_map(|layer| layer.elements.iter()).filter_map(stroke_path).map(|path| format!("stroke: {}", path.to_svg()));
    let page_elements = page.layers.iter().flat_map(|layer| layer.elements.iter().cloned()).collect();
    let outlined = drafting.typesetter.shape(page_elements, rasm_drafting::text::Output::Outlines(accuracy))?;
    let paper_paths = outlined.iter().filter_map(fill_region).map(|region| format!("ink: {}", region.to_path(accuracy.get()).to_svg()));
    let svg_paths = model_paths.chain(paper_paths).join("\n");
    insta::assert_snapshot!("composed-sheet-wipeouts", svg_paths);
    Ok(())
}
