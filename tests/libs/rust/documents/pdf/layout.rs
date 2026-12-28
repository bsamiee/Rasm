use core::cell::Cell;
use core::panic::Location;
use std::collections::BTreeSet;
use std::sync::Arc;

use color::OpaqueColor;
use krilla::tagging::Tag;
use kurbo::{Point, Rect, Size};
use linebender_resource_handle::Blob;
use nonempty_collections::{NEVec, nev};
use pdf_oxide::structure::{StructChild, StructType};
use rasm_drafting::text::Typesetter;
use rasm_drawing::pages::Layer;
use rasm_drawing::text::{FontStyle, Span, Text};
use rasm_drawing::{Color, Element, Placement};
use rasm_pdf::authoring::{Options, Structure, author};
use rasm_pdf::authoring::layout::{Break, Fragment, PaginationError, Regions, paginate, paragraph};
use rasm_pdf::proofs::Renderer;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::errors::Failure;
use crate::fixtures::{base_options, raster, rect_fill, simple_page};

// --- [PAGINATION] -----------------------------------------------------------------------

#[test]
fn pagination_balances_columns_and_respects_forced_page_boundaries() -> Result<(), PaginationError> {
    let columns = Regions::new(Size::new(40.0, 100.0), nev![Point::new(12.0, 8.0), Point::new(60.0, 8.0), Point::new(108.0, 8.0)])?;
    let fragments = [25.0, 35.0, 40.0, 50.0, 100.0].into_iter().enumerate().map(|(index, height)| Fragment {
        size: Size::new(32.0, height),
        after: match index {
            3 => Break::Page,
            _ => Break::default(),
        },
        content: Box::new(index),
    });
    let pages = paginate(&columns, fragments)?;
    let positions = pages.iter().flatten().map(|placement| (*placement.content, placement.area.origin())).collect::<Vec<_>>();
    assert_eq!(pages.iter().map(Vec::len).collect::<Vec<_>>(), [4, 1]);
    assert_eq!(positions, [
        (0, Point::new(12.0, 8.0)),
        (1, Point::new(12.0, 33.0)),
        (2, Point::new(60.0, 8.0)),
        (3, Point::new(60.0, 48.0)),
        (4, Point::new(12.0, 8.0)),
    ]);
    Ok(())
}

#[test]
fn pagination_honors_keep_and_penalties_without_creating_blank_regions() -> Result<(), PaginationError> {
    let regions = Regions::new(Size::new(40.0, 80.0), nev![Point::ORIGIN])?;
    let items = [30.0, 20.0, 30.0, 30.0].into_iter().zip([
        Break::default(),
        Break::Column { penalty: u16::MAX, .. },
        Break::Keep,
        Break::Page,
    ]).enumerate().map(|(index, (height, after))| Fragment { size: Size::new(25.0, height), after, content: index });

    let pages = paginate(&regions, items)?;
    assert_eq!(pages.iter().map(Vec::len).collect::<Vec<_>>(), [1, 3]);
    let impossible = paginate(&regions, [
        Fragment { size: Size::new(30.0, 41.0), after: Break::Keep, content: () },
        Fragment { size: Size::new(30.0, 41.0), after: Break::default(), content: () },
    ]);
    assert!(matches!(impossible, Err(PaginationError::Breaks { fragments, .. }) if fragments == (0..2)));
    Ok(())
}

#[test]
fn pagination_applies_both_neighbor_minima_to_an_interior_continuation() -> Result<(), PaginationError> {
    let regions = Regions::new(Size::new(40.0, 25.0), nev![Point::ORIGIN])?;
    let fragments = (0..5).map(|index| Fragment {
        size: Size::new(40.0, 10.0),
        after: match index {
            1..=2 => Break::Column { before: 2, after: 2, .. },
            _ => Break::Keep,
        },
        content: index,
    });
    assert!(matches!(paginate(&regions, fragments), Err(PaginationError::Breaks { fragments, .. }) if fragments == (0..5)));
    Ok(())
}

#[test]
fn pagination_repeats_page_origins_across_forced_breaks() -> Result<(), PaginationError> {
    let regions = Regions::repeating(Size::new(40.0, 60.0), nev![
        nev![Point::new(16.0, 8.0), Point::new(64.0, 8.0)],
        nev![Point::new(8.0, 12.0)],
    ])?;
    let story = ["Title", "Opening", "Body", "Figure", "Notes"].into_iter().enumerate().map(|(index, text)| Fragment {
        size: Size::new(40.0, 60.0),
        after: match index {
            0 | 4 => Break::Page,
            _ => Break::default(),
        },
        content: text,
    }.map(|label| (label, index)));

    let pages = paginate(&regions, story)?;
    assert_eq!(pages.iter().map(Vec::len).collect::<Vec<_>>(), [1, 1, 2, 1]);
    assert_eq!(pages.into_iter().flatten().map(|placement| (placement.content, placement.column, placement.area.origin())).collect::<Vec<_>>(), [
        (("Title", 0), 0, Point::new(16.0, 8.0)),
        (("Opening", 1), 0, Point::new(8.0, 12.0)),
        (("Body", 2), 0, Point::new(16.0, 8.0)),
        (("Figure", 3), 1, Point::new(64.0, 8.0)),
        (("Notes", 4), 0, Point::new(8.0, 12.0)),
    ]);
    Ok(())
}

#[test]
fn pagination_keeps_indivisible_groups_and_retains_their_fragment_counts() -> Result<(), PaginationError> {
    let regions = Regions::new(Size::new(40.0, 30.0), nev![Point::ORIGIN])?;
    let story = [10.0, 0.0, 10.0, 10.0, 0.0, 10.0, 20.0].into_iter().enumerate().map(|(index, height)| Fragment {
        size: Size::new(40.0, height),
        after: match index {
            2 => Break::Column { before: 3, after: 3, .. },
            5 => Break::default(),
            _ => Break::Keep,
        },
        content: index,
    });
    let pages = paginate(&regions, story)?;
    assert_eq!(pages.iter().map(Vec::len).collect::<Vec<_>>(), [3, 3, 1]);
    assert_eq!(pages[0].iter().map(|item| item.area.y0).collect::<Vec<_>>(), [0.0, 10.0, 10.0]);
    assert_eq!(pages.into_iter().flatten().map(|item| item.content).collect::<Vec<_>>(), (0..7).collect::<Vec<_>>());
    Ok(())
}

#[test]
fn pagination_reports_the_first_unplaceable_section_before_advancing_the_story() -> Result<(), PaginationError> {
    let regions = Regions::new(Size::new(40.0, 30.0), nev![Point::ORIGIN])?;
    let read = Cell::new(0);
    let heights = [10.0, 20.0, 20.0, 20.0, 100.0, 20.0];
    let story = heights.into_iter().enumerate().map(|(index, height)| Fragment {
        size: Size::new(40.0, height),
        after: match index {
            0 | 2 => Break::Page,
            1 => Break::Keep,
            _ => Break::default(),
        },
        content: index,
    }).inspect(|_| read.set(read.get() + 1));

    assert!(matches!(paginate(&regions, story), Err(PaginationError::Breaks { fragments, .. }) if fragments == (1..3)));
    assert!(read.get() < heights.len());
    Ok(())
}

#[test]
fn paragraph_preserves_shaped_unicode_and_widow_orphan_constraints_in_a_publication() -> Result<(), Failure> {
    let family = "Libertinus Serif";
    let fonts = typst_kit::fonts::embedded().filter_map(|(font, info)| (info.family == family).then(|| Blob::new(Arc::new(font.data().clone()))));
    let mut typesetter = Typesetter::new(fonts, [], []).map_err(|_| Location::caller())?;
    let content = "Café au lait\nLes océans\nFaçades du port\nL’été arrive\nÀ demain";
    let styled = "océans";
    let start = content.find(styled).ok_or(Location::caller())?;
    let text = Text {
        content: content.into(),
        family: family.into(),
        size: StrictlyPositiveFinite::new(8.0)?,
        placement: Placement::default(),
        max_advance: Some(PositiveFinite::new(120.0)?),
        line_height: Some(PositiveFinite::new(18.0)?),
        spans: vec![Span { range: (start..start + styled.len()).into(), style: Some(FontStyle::Italic), .. }],
        ..
    };
    let lines = paragraph(&mut typesetter, text, [2, 2]).map_err(|_| Location::caller())?;
    assert_eq!(lines.len(), 5);
    let line = &lines[1].content;
    let regular = line.first().ok_or(Location::caller())?.font.data.id();
    let italic = line.last().ok_or(Location::caller())?.font.data.id();
    assert_ne!(regular, italic);
    let height = lines[..4].iter().map(|fragment| fragment.size.height).sum();
    let rows = Regions::new(Size::new(120.0, height), nev![Point::new(8.0, 15.0)]).map_err(|_| Location::caller())?;
    let body_fragments = lines.into_iter().map(|line| line.map(Some));
    let picture = Fragment::new(Size::new(45.0, 16.0), None);
    let ruled = core::iter::once(picture).chain(body_fragments);
    let pages = paginate(&rows, ruled).map_err(|_| Location::caller())?;
    let page_count = pages.len();
    let body = pages.into_iter().enumerate().map(|(index, placements)| {
        let inks = Color::Srgb(OpaqueColor::new([0.0; 3]));
        let mut pictures = Vec::new();
        let mut text = Vec::new();
        placements.into_iter().try_for_each(|position| match position.content {
            Some(_) => position.into_elements(|content| {
                content.into_iter().flatten().map(|run| Element::Glyphs { run, color: inks.clone(), .. }).collect()
            }).map(|runs| text.extend(runs)).map_err(|_| Failure::from(Location::caller())),
            None => rect_fill(position.area, [0.3, 0.2, 0.7]).map(|field| pictures.push(field)),
        })?;
        let folio = rect_fill(Rect::new(8.0, 5.0, 8.0 + f64::from(u32::try_from(page_count - index)?), 9.0), [0.2, 0.6, 0.2])?;
        simple_page(Size::new(136.0, height + 23.0), vec![
            Layer { name: "Running furniture".into(), elements: vec![folio], .. },
            Layer { name: "Body".into(), elements: text, .. },
            Layer { name: "Figures".into(), elements: pictures, .. },
        ])
    }).collect::<Result<Vec<_>, _>>()?;
    let logical = body.iter().enumerate().flat_map(|(page, drawing)| {
        drawing.layers[1].elements.iter().enumerate().map(move |(index, _)| Structure::Element { page, layer: 1, index })
    }).collect::<Vec<_>>();
    let count = logical.len();
    let figure = Structure::Group { tag: Tag::Figure(Some("Registration swatch".into())).into(), children: vec![Structure::Element { page: 0, layer: 2, index: 0 }] };
    let paragraph = Structure::Group { tag: Tag::P.into(), children: logical };
    let options = Options { structure: vec![figure, paragraph], ..base_options()?.clone() };
    let document = author(NEVec::try_from_vec(body).ok_or(Location::caller())?, &options)?;
    let independent = pdf_oxide::PdfDocument::from_bytes(document.bytes().to_vec())?;
    let pages = [0, 1].try_map(|index| independent.extract_text(index))?;
    assert_eq!(document.page_count(), 2);
    assert_eq!(pages.join(" ").split_whitespace().collect::<Vec<_>>(), content.split_whitespace().collect::<Vec<_>>());
    assert!(pages[0].contains("Les océans") && !pages[0].contains("L’été arrive"));
    assert!(pages[1].contains("L’été arrive") && pages[1].contains("À demain"));

    let tree = independent.structure_tree()?.ok_or(Location::caller())?;
    let root = tree.root_elements.first().ok_or(Location::caller())?;
    let paragraph = root.children.iter().find_map(|child| match child {
        StructChild::StructElem(element) if element.struct_type == StructType::P => Some(element),
        _ => None,
    }).ok_or(Location::caller())?;
    assert_eq!(paragraph.children.len(), count);
    let spanned = paragraph.children.iter().map(|child| match child {
        StructChild::MarkedContentRef { page, .. } => Ok(*page),
        _ => Err(Location::caller()),
    }).collect::<Result<BTreeSet<_>, _>>()?;
    assert_eq!(spanned.len(), 2);
    assert!(root.children.iter().any(|child| matches!(child, StructChild::StructElem(element) if element.alt_text.as_deref() == Some("Registration swatch"))));

    let screen = raster(72.0)?;
    let mut render = Renderer::new(&document, &screen)?;
    let [first, second] = [0, 1].try_map(|page| render.render(page, None).map(|proof| proof.image))?;
    let running = first.get_pixel(9, 6).0;
    let swatch = first.get_pixel(12, 19).0;
    assert!(running[1] > running[0]);
    assert!(swatch[2] > swatch[0] && swatch[0] > swatch[1]);
    assert_eq!(second.get_pixel(9, 6).0, [u8::MAX; 4]);
    Ok(())
}
