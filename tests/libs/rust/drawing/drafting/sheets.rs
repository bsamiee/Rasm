use core::assert_matches;
use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use enum_map::enum_map;
use indexmap::IndexMap;
use kurbo::{Affine, Line, ParamCurve as _, Point, Rect, Shape as _, Size};
use linesweeper::FillRule;
use rasm_drafting::{Annotation, Base, Definition, DraftingError, Fit, Instance, Label, Layer, Lookup, Mention, Note, Reference, Set, Sheet, Usage, Viewport, compose, draw, raster};
use rasm_drawing::pages::{self, Destination, Scale};
use rasm_drawing::{Element, Path, Placement, Region, Resolution, Visibility};
use rstest::rstest;
use strict_num::NormalizedF64;
use uom::si::f64::LinearNumberDensity;
use uom::si::linear_number_density::per_millimeter;

use crate::{Failure, black_pen, default_style, test_typesetter};

// --- [OPERATIONS] ----------------------------------------------------------------------

const ONE_BY_ONE_PNG: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
];

fn line_intervals(elements: &[Element], y: f64) -> Vec<(f64, f64)> {
    let mut intervals = elements
        .iter()
        .flat_map(|element| match element {
            Element::Stroke { path, .. } => path
                .segments()
                .filter_map(|segment| {
                    let [start, end] = [segment.start(), segment.end()];
                    ((start.y - y).abs() < 1.0e-6 && (end.y - y).abs() < 1.0e-6).then_some((start.x.min(end.x), start.x.max(end.x)))
                })
                .collect(),
            Element::Clip { elements: nested, .. } => line_intervals(nested, y),
            Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => Vec::new(),
        })
        .collect::<Vec<_>>();
    intervals.sort_by(|left, right| left.0.total_cmp(&right.0));
    intervals
}

#[track_caller]
fn assert_wiped(elements: &[Element], y: f64, expected: &[(f64, f64)]) {
    let got = line_intervals(elements, y);
    assert_eq!(got.len(), expected.len(), "line y={y}, got {got:?}, expected {expected:?}");
    for ((low, high), &(want_low, want_high)) in got.into_iter().zip(expected) {
        assert_abs_diff_eq!(low, want_low, epsilon = 1.0e-3);
        assert_abs_diff_eq!(high, want_high, epsilon = 1.0e-3);
    }
}

#[test]
fn raster_places_png_by_contain_and_density_and_refuses_corrupt_bytes() -> Result<(), Failure> {
    let style = default_style()?;
    let png = Arc::<[u8]>::from(ONE_BY_ONE_PNG);
    let contained = raster(Arc::clone(&png), Fit::Contain(Rect::new(0.0, 0.0, 20.0, 10.0)), style.unit, NormalizedF64::ONE)?;
    let Element::Placed { placement, .. } = contained else {
        return Err(Failure::Missing("Placed raster"));
    };
    let box_contain = placement.transform_rect_bbox(Rect::new(0.0, 0.0, 1.0, 1.0));
    assert_abs_diff_eq!(box_contain.width(), 10.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(box_contain.height(), 10.0, epsilon = 1.0e-6);

    let density = Resolution::try_new(LinearNumberDensity::new::<per_millimeter>(0.5))?;
    let sized = raster(png, Fit::Density { origin: Point::new(5.0, 6.0), density }, style.unit, NormalizedF64::ONE)?;
    let Element::Placed { placement: dens_place, .. } = sized else {
        return Err(Failure::Missing("Density raster"));
    };
    let box_dens = dens_place.transform_rect_bbox(Rect::new(0.0, 0.0, 1.0, 1.0));
    assert_abs_diff_eq!(box_dens.width(), 2.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(box_dens.x0, 5.0, epsilon = 1.0e-6);

    let corrupt = raster(Arc::from(b"not-an-image".as_slice()), Fit::Contain(Rect::new(0.0, 0.0, 10.0, 10.0)), style.unit, NormalizedF64::ONE);
    assert_matches!(corrupt, Err(DraftingError::Image(_)));
    Ok(())
}

#[test]
fn sheet_set_validates_duplicate_viewports_unknown_layers_and_unknown_references() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = Arc::new(default_style()?);
    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><text id="n" x="1" y="8" font-family="Libertinus Serif" font-size="6" fill="#000">0</text></svg>"##;
    let marker = Arc::new(Definition::new(&mut typesetter, svg, &Base::Center, style.unit, style.tolerance)?);
    let one = NonZero::new(1).ok_or(Failure::Missing("nonzero"))?;
    let vp = Viewport { placement: Placement::default(), scale: Scale { paper: one, model: one }, .. };

    let layers = IndexMap::from([(Arc::from("base"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Visible })]);
    let sheets = IndexMap::from([
        (Arc::from("A101"), Sheet { size: Size::new(200.0, 100.0), style: Arc::clone(&style), viewports: IndexMap::from([(Arc::from("plan"), vp.clone())]), .. }),
        (
            Arc::from("A102"),
            Sheet {
                size: Size::new(200.0, 100.0),
                style,
                viewports: IndexMap::from([(Arc::from("plan"), vp)]),
                layers: BTreeMap::from([(
                    Arc::from("ghost"),
                    Layer {
                        references: vec![Reference {
                            view: Arc::from("missing_view"),
                            marker: Instance { definition: marker, at: Point::ORIGIN, .. },
                            mentions: enum_map! { Mention::Number => Some(Arc::from("n")), Mention::Sheet => None },
                        }],
                        ..
                    },
                )]),
                ..
            },
        ),
    ]);
    let Err(errors) = Set::new(layers, sheets) else {
        return Err(Failure::Missing("Set validation errors"));
    };
    assert_eq!(errors.len().get(), 3, "all three independent set defects: {errors:?}");
    assert!(errors.iter().any(|err| matches!(err, DraftingError::Duplicate { name, sheets: owners } if name.as_ref() == "plan" && owners[0].as_ref() == "A101" && owners[1].as_ref() == "A102")));
    assert!(
        errors.iter().any(|err| matches!(err, DraftingError::Within { source, .. } if matches!(source.as_ref(), DraftingError::Unknown { lookup: Lookup::Layer, name } if name.as_ref() == "ghost")))
    );
    assert!(
        errors
            .iter()
            .any(|err| matches!(err, DraftingError::Within { source, .. } if matches!(source.as_ref(), DraftingError::Unknown { lookup: Lookup::Viewport, name } if name.as_ref() == "missing_view")))
    );
    Ok(())
}

#[rstest]
#[case::both_print(Visibility::Visible, Visibility::Visible, &[Usage::Print, Usage::View])]
#[case::print_only(Visibility::Visible, Visibility::Hidden, &[Usage::Print])]
#[case::view_only(Visibility::Hidden, Visibility::Visible, &[Usage::View])]
#[stacksafe::stacksafe]
fn compose_resolves_cross_sheet_references_and_wipes_model_behind_visible_annotations_only(#[case] print: Visibility, #[case] view: Visibility, #[case] usages: &[Usage]) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = Arc::new(default_style()?);
    let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12">
        <circle cx="6" cy="6" r="5" fill="#ffffff" stroke="#000000" stroke-width="0.5"/>
        <text id="num" x="6" y="5" text-anchor="middle" font-family="Libertinus Serif" font-size="4" fill="#000">0</text>
        <text id="sht" x="6" y="10" text-anchor="middle" font-family="Libertinus Serif" font-size="4" fill="#000">S</text>
    </svg>"##;
    let marker = Arc::new(Definition::new(&mut typesetter, svg, &Base::Center, style.unit, style.tolerance)?);
    let one = NonZero::new(1).ok_or(Failure::Missing("nonzero"))?;

    let layers = IndexMap::from([
        (Arc::from("model"), enum_map! { Usage::Print => print, Usage::View => view }),
        (Arc::from("notes"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Visible }),
        (Arc::from("hidden_notes"), enum_map! { Usage::Print => Visibility::Hidden, Usage::View => Visibility::Hidden }),
        (Arc::from("non_printing"), enum_map! { Usage::Print => Visibility::Hidden, Usage::View => Visibility::Visible }),
        (Arc::from("print_only"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Hidden }),
        (Arc::from("model (Print)"), enum_map! { Usage::Print => Visibility::Visible, Usage::View => Visibility::Hidden }),
    ]);

    let wall_line_visible_mask = Element::Stroke { path: Path::try_new(Line::new((0.0, 20.0), (40.0, 20.0)).to_path(1.0e-3))?, pen: black_pen(0.25)?, linetype: None };
    let wall_line_hidden_mask = Element::Stroke { path: Path::try_new(Line::new((0.0, 50.0), (40.0, 50.0)).to_path(1.0e-3))?, pen: black_pen(0.25)?, linetype: None };
    let wall_line_nonprint_mask = Element::Stroke { path: Path::try_new(Line::new((0.0, 80.0), (40.0, 80.0)).to_path(1.0e-3))?, pen: black_pen(0.25)?, linetype: None };

    let wall_line_print_mask = Element::Stroke { path: Path::try_new(Line::new((0.0, 95.0), (40.0, 95.0)).to_path(1.0e-3))?, pen: black_pen(0.25)?, linetype: None };

    let note = |y: f64, content: &str| Annotation::Note(Note { at: Point::new(20.0, y), label: Label { content: Arc::from(content), .. }, .. });
    let visible = note(20.0, "WIPE");
    let hidden = note(50.0, "SECRET");
    let view_only = note(80.0, "NOPLOT");
    let print_only = note(95.0, "PLOT");
    let print_only_mask = draw(&mut typesetter, &style, Placement::default(), [&print_only])?.mask.bounding_box();
    let visible_mask = draw(&mut typesetter, &style, Placement::default(), [&visible])?.mask.bounding_box();
    let view_only_mask = draw(&mut typesetter, &style, Placement::default(), [&view_only])?.mask.bounding_box();
    assert!(visible_mask.x0 > 0.0 && visible_mask.x1 < 40.0 && visible_mask.y0 < 20.0 && visible_mask.y1 > 20.0, "mask crosses line: {visible_mask:?}");
    assert!(view_only_mask.x0 > 0.0 && view_only_mask.x1 < 40.0 && view_only_mask.y0 < 80.0 && view_only_mask.y1 > 80.0, "mask crosses line: {view_only_mask:?}");

    assert!(print_only_mask.x0 > 0.0 && print_only_mask.x1 < 40.0 && print_only_mask.y0 < 95.0 && print_only_mask.y1 > 95.0, "mask crosses line: {print_only_mask:?}");

    let sheet_1 = Sheet {
        size: Size::new(200.0, 120.0),
        style: Arc::clone(&style),
        viewports: IndexMap::from([(
            Arc::from("plan"),
            Viewport {
                placement: Placement::default(),
                scale: Scale { paper: one, model: one },
                boundary: Some(Region::new(Rect::new(0.0, 0.0, 100.0, 100.0), FillRule::NonZero, style.tolerance)?),
                layers: BTreeMap::from([
                    (Arc::from("model"), Layer { elements: vec![wall_line_visible_mask, wall_line_hidden_mask, wall_line_nonprint_mask, wall_line_print_mask], .. }),
                    (
                        Arc::from("notes"),
                        Layer {
                            annotations: vec![visible],
                            references: vec![Reference {
                                view: Arc::from("detail"),
                                marker: Instance { definition: marker, at: Point::new(80.0, 20.0), .. },
                                mentions: enum_map! { Mention::Number => Some(Arc::from("num")), Mention::Sheet => Some(Arc::from("sht")) },
                            }],
                            ..
                        },
                    ),
                    (Arc::from("hidden_notes"), Layer { annotations: vec![hidden], .. }),
                    (Arc::from("non_printing"), Layer { annotations: vec![view_only], .. }),
                    (Arc::from("print_only"), Layer { annotations: vec![print_only], .. }),
                ]),
            },
        )]),
        ..
    };

    let sheet_2 = Sheet {
        size: Size::new(200.0, 120.0),
        style,
        viewports: IndexMap::from([(Arc::from("detail"), Viewport { placement: Placement::default(), scale: Scale { paper: one, model: one }, .. })]),
        ..
    };

    let set = Set::new(layers, IndexMap::from([(Arc::from("A101"), sheet_1), (Arc::from("A201"), sheet_2)]))?;
    let pages = compose(&mut typesetter, set)?;
    assert_eq!(pages.len(), 2);

    let model = &pages[0].viewports[0].layers;
    assert_eq!(model.len(), usages.len(), "model split across visibly different usages");
    let names = model.iter().map(|layer| layer.name.as_ref()).collect::<BTreeSet<_>>();
    assert_eq!(names.len(), model.len(), "DWG layer names must be distinct");
    assert!(!names.contains("model (Print)"), "generated usage names must not collide with declared layer names");
    let view_intervals = [(0.0, view_only_mask.x0), (view_only_mask.x1, 40.0)];
    let print_intervals = [(0.0, print_only_mask.x0), (print_only_mask.x1, 40.0)];
    for &usage in usages {
        let matching = model
            .iter()
            .filter(|layer| match usage {
                Usage::Print => layer.print == Visibility::Visible,
                Usage::View => layer.view == Visibility::Visible,
            })
            .collect::<Vec<_>>();
        let &[model_layer] = matching.as_slice() else {
            return Err(Failure::Missing("one model layer for requested usage"));
        };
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
    }

    let [link] = pages[0].links.as_slice() else {
        return Err(Failure::Missing("one cross-sheet link"));
    };
    assert_matches!(link.destination, Destination::Page { index: 1, area: None });

    let notes_layer = pages[0].layers.iter().find(|layer| layer.name.as_ref() == "notes").ok_or(Failure::Missing("notes layer"))?;
    let mut note_texts: Vec<&str> = notes_layer
        .elements
        .iter()
        .flat_map(|el| match el {
            Element::Clip { elements: inner, .. } => inner.as_slice(),
            _ => core::slice::from_ref(el),
        })
        .filter_map(|el| match el {
            Element::Glyphs { run, .. } => Some(run.text.as_ref()),
            _ => None,
        })
        .collect();
    note_texts.sort_unstable();
    assert_eq!(note_texts, ["1", "A201", "WIPE"]);
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn wipeout_is_rebased_to_model_space_and_does_not_leak_between_viewports() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = Arc::new(default_style()?);
    let accuracy = style.tolerance;
    let model = Element::Stroke { path: Path::try_new(Line::new((0.0, 20.0), (80.0, 20.0)).to_path(1.0e-3))?, pen: black_pen(0.25)?, linetype: None };
    let note = Annotation::Note(Note { at: Point::new(40.0, 20.0), label: Label { content: Arc::from("SCALE"), .. }, .. });
    let placement = Placement::try_new(Affine::translate((10.0, 5.0)))?;
    let scaled = Placement::try_new(*placement * Affine::scale(0.5))?;
    let mask = draw(&mut typesetter, &style, scaled, [&note])?.mask.bounding_box();
    let declared = IndexMap::from([(Arc::from("model"), enum_map! { _ => Visibility::Visible }), (Arc::from("notes"), enum_map! { _ => Visibility::Visible })]);
    let sheet = Sheet {
        size: Size::new(200.0, 100.0),
        style,
        viewports: IndexMap::from([
            (
                Arc::from("half"),
                Viewport {
                    placement,
                    scale: Scale { paper: NonZero::<u32>::MIN, model: NonZero::new(2).ok_or(Failure::Missing("half scale"))? },
                    layers: BTreeMap::from([(Arc::from("model"), Layer { elements: vec![model.clone()], .. }), (Arc::from("notes"), Layer { annotations: vec![note], .. })]),
                    ..
                },
            ),
            (
                Arc::from("full"),
                Viewport {
                    placement: Placement::default(),
                    scale: Scale { paper: NonZero::<u32>::MIN, model: NonZero::<u32>::MIN },
                    layers: BTreeMap::from([(Arc::from("model"), Layer { elements: vec![model], .. })]),
                    ..
                },
            ),
        ]),
        ..
    };
    let pages = compose(&mut typesetter, Set::new(declared, IndexMap::from([(Arc::from("A"), sheet)]))?)?;
    let [page] = pages.as_slice() else {
        return Err(Failure::Missing("one sheet"));
    };
    let [half, full] = page.viewports.as_slice() else {
        return Err(Failure::Missing("two viewports"));
    };
    let [half_model] = half.layers.as_slice() else {
        return Err(Failure::Missing("one shared-usage layer in scaled viewport"));
    };
    let [full_model] = full.layers.as_slice() else {
        return Err(Failure::Missing("one shared-usage layer in unmasked viewport"));
    };
    assert_eq!((half_model.name.as_ref(), full_model.name.as_ref()), ("model", "model"));
    assert_eq!((half_model.print, half_model.view), (Visibility::Visible, Visibility::Visible));
    assert_wiped(&half_model.elements, 20.0, &[(0.0, 2.0 * (mask.x0 - 10.0)), (2.0 * (mask.x1 - 10.0), 80.0)]);
    assert_wiped(&full_model.elements, 20.0, &[(0.0, 80.0)]);
    let viewport_elements = page.viewports.iter().map(|viewport| pages::paper(viewport.clone())).collect::<Result<Vec<_>, _>>()?;
    let model_paths = viewport_elements.iter().flatten().flat_map(|layer| layer.elements.iter()).filter_map(|element| match element {
        Element::Stroke { path, .. } => Some(format!("stroke: {}", path.to_svg())),
        _ => None,
    });
    let page_elements = page.layers.iter().flat_map(|layer| layer.elements.iter().cloned()).collect();
    let outlined = typesetter.shape(page_elements, rasm_drafting::Output::Outlines(accuracy))?;
    let paper_paths = outlined.iter().filter_map(|element| match element {
        Element::Fill { region, .. } => Some(format!("ink: {}", region.to_path(accuracy.get()).to_svg())),
        _ => None,
    });
    let svg_paths = model_paths.chain(paper_paths).collect::<Vec<_>>().join("\n");
    insta::with_settings!({ prepend_module_to_snapshot => false }, {
        insta::assert_snapshot!("composed-sheet-wipeouts", svg_paths);
    });
    Ok(())
}
