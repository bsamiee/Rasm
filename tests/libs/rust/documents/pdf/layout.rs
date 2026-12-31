use core::assert_matches;
use core::cell::Cell;
use core::panic::Location;
use std::collections::BTreeSet;
use std::sync::Arc;

use color::OpaqueColor;
use krilla::tagging::Tag;
use kurbo::{Point, Rect, Size};
use linebender_resource_handle::Blob;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _, nev};
use pdf_oxide::structure::{StructChild, StructType};
use rasm_drafting::text::Typesetter;
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::text::{FontStyle, GlyphRun, Span, Text};
use rasm_drawing::{Color, Element, Placement};
use rasm_pdf::authoring::layout::{Break, Fragment, PaginationError, Positioned, Regions, paginate, paragraph};
use rasm_pdf::authoring::{Options, Structure, author};
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{PdfError, Subject};
use rstest::rstest;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::errors::Failure;
use crate::fixtures::{base_options, raster, rect_fill, simple_page};

// --- [FIXTURES] ------------------------------------------------------------------------

fn fragments(width: f64, specifications: impl IntoIterator<Item = (f64, Break)>) -> impl Iterator<Item = Fragment<usize>> {
    specifications.into_iter().enumerate().map(move |(content, (height, after))| Fragment { size: Size::new(width, height), content, after })
}

fn publication_page(placements: Vec<Positioned<Option<Vec<GlyphRun>>>>, height: f64, folio_width: f64) -> Result<Page, Failure> {
    let (body, figures): (Vec<_>, Vec<_>) = placements.into_iter().partition(|placement| placement.content.is_some());
    let located = |errors: NEVec<rasm_drawing::LineworkError>| PdfError::Refused(errors.into_nonempty_iter().map(|error| (Subject::Page(0), error.into())).collect());
    let text = body
        .into_iter()
        .map(|position| position.into_elements(|glyphs| glyphs.into_iter().flatten().map(|run| Element::Glyphs { run, color: Color::Srgb(OpaqueColor::new([0.0; 3])), .. }).collect()))
        .collect::<Result<Vec<_>, _>>()
        .map_err(located)?
        .into_iter()
        .flatten()
        .collect();
    let illustrations = figures.into_iter().map(|figure| rect_fill(figure.area, [0.3, 0.2, 0.7])).collect::<Result<_, _>>()?;
    let folio = rect_fill(Rect::new(8.0, 5.0, 8.0 + folio_width, 9.0), [0.2, 0.6, 0.2])?;
    simple_page(Size::new(136.0, height + 23.0), vec![Layer { name: "Running furniture".into(), elements: vec![folio], .. }, Layer { name: "Body".into(), elements: text, .. }, Layer {
        name: "Figures".into(),
        elements: illustrations,
        ..
    }])
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PAGINATION]

#[test]
fn pagination_balances_columns_and_respects_forced_page_boundaries() -> Result<(), PaginationError> {
    let columns = Regions::new(Size::new(40.0, 100.0), nev![Point::new(12.0, 8.0), Point::new(60.0, 8.0), Point::new(108.0, 8.0)])?;
    let story = fragments(32.0, [(25.0, Break::default()), (35.0, Break::default()), (40.0, Break::default()), (50.0, Break::Page), (100.0, Break::default())]);
    let pages = paginate(&columns, story.map(|page| page.map(Box::new)))?;
    let positions = pages.iter().flatten().map(|placement| (*placement.content, placement.area.origin())).collect::<Vec<_>>();
    assert_eq!(pages.iter().map(Vec::len).collect::<Vec<_>>(), [4, 1]);
    assert_eq!(positions, [(0, Point::new(12.0, 8.0)), (1, Point::new(12.0, 33.0)), (2, Point::new(60.0, 8.0)), (3, Point::new(60.0, 48.0)), (4, Point::new(12.0, 8.0)),]);
    Ok(())
}

#[test]
fn pagination_honors_keep_and_penalties_without_creating_blank_regions() -> Result<(), PaginationError> {
    let regions = Regions::new(Size::new(40.0, 80.0), nev![Point::ORIGIN])?;
    let story = fragments(25.0, [(30.0, Break::default()), (20.0, Break::Column { penalty: u16::MAX, .. }), (30.0, Break::Keep), (30.0, Break::Page)]);
    let pages = paginate(&regions, story)?;
    assert_eq!(pages.iter().map(Vec::len).collect::<Vec<_>>(), [1, 3]);
    Ok(())
}

#[rstest]
#[case::indivisible(80.0, &[(41.0, Break::Keep), (41.0, Break::Column { .. })])]
#[case::neighbor_minima(25.0, &[
    (10.0, Break::Keep),
    (10.0, Break::Column { before: 2, after: 2, .. }),
    (10.0, Break::Column { before: 2, after: 2, .. }),
    (10.0, Break::Keep),
    (10.0, Break::Keep),
])]
fn pagination_reports_impossible_column_breaks(#[case] height: f64, #[case] story: &[(f64, Break)]) -> Result<(), PaginationError> {
    let regions = Regions::new(Size::new(40.0, height), nev![Point::ORIGIN])?;
    assert_matches!(paginate(&regions, fragments(40.0, story.iter().copied())), Err(PaginationError::Breaks { fragments, .. }) if fragments == (0..story.len()));
    Ok(())
}

#[test]
fn pagination_repeats_page_origins_across_forced_breaks() -> Result<(), PaginationError> {
    let regions = Regions::repeating(Size::new(40.0, 60.0), nev![nev![Point::new(16.0, 8.0), Point::new(64.0, 8.0)], nev![Point::new(8.0, 12.0)],])?;
    let story = ["Title", "Opening", "Body", "Figure", "Notes"].into_iter().enumerate().map(|(index, text)| {
        Fragment {
            size: Size::new(40.0, 60.0),
            after: match index {
                0 | 4 => Break::Page,
                _ => Break::default(),
            },
            content: text,
        }
        .map(|label| (label, index))
    });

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
    let story = fragments(40.0, [
        (10.0, Break::Keep),
        (0.0, Break::Keep),
        (10.0, Break::Column { before: 3, after: 3, .. }),
        (10.0, Break::Keep),
        (0.0, Break::Keep),
        (10.0, Break::default()),
        (20.0, Break::Keep),
    ]);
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
    let specifications = [(10.0, Break::Page), (20.0, Break::Keep), (20.0, Break::Page), (20.0, Break::default()), (100.0, Break::default()), (20.0, Break::default())];
    let story = fragments(40.0, specifications).inspect(|_| read.set(read.get() + 1));
    assert_matches!(paginate(&regions, story), Err(PaginationError::Breaks { fragments, .. }) if fragments == (1..3));
    assert!(read.get() < specifications.len());
    Ok(())
}

// --- [PUBLICATION]

#[test]
fn paragraph_preserves_shaped_unicode_and_widow_orphan_constraints_in_a_publication() -> Result<(), Failure> {
    let family = "Libertinus Serif";
    let fonts = typst_kit::fonts::embedded().filter_map(|(font, info)| (info.family == family).then(|| Blob::new(Arc::new(font.data().clone()))));
    let content = "Café au lait\nLes océans\nFaçades du port\nL’été arrive\nÀ demain";
    let failure =
        |errors: NEVec<rasm_drafting::DraftingError>| PdfError::Refused(errors.into_nonempty_iter().map(|source| (Subject::Page(0), PdfError::Typesetting { text: content.into(), source })).collect());
    let mut typesetter = Typesetter::new(fonts, [], []).map_err(failure)?;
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
    let lines = paragraph(&mut typesetter, text, [2, 2]).map_err(failure)?;
    assert_eq!(lines.len(), 5);
    let styled_runs = &lines[1].content;
    let regular = styled_runs.first().ok_or(Location::caller())?.font.data.id();
    let italic = styled_runs.last().ok_or(Location::caller())?.font.data.id();
    assert_ne!(regular, italic);
    let height = lines[..4].iter().map(|fragment| fragment.size.height).sum();
    let regions = Regions::new(Size::new(120.0, height), nev![Point::new(8.0, 15.0)]).map_err(PdfError::from)?;
    let picture = Fragment::new(Size::new(45.0, 16.0), None);
    let flow = paginate(&regions, core::iter::once(picture).chain(lines.into_iter().map(|line| line.map(Some)))).map_err(PdfError::from)?;
    let pages = flow.len();
    let body = flow.into_iter().enumerate().map(|(index, positions)| publication_page(positions, height, f64::from(u32::try_from(pages - index)?))).collect::<Result<Vec<_>, Failure>>()?;
    let logical =
        body.iter().enumerate().flat_map(|(page, drawing)| drawing.layers[1].elements.iter().enumerate().map(move |(index, _)| Structure::Element { page, layer: 1, index })).collect::<Vec<_>>();
    let count = logical.len();
    let figure = Structure::Group { tag: Tag::Figure(Some("Registration swatch".into())).into(), children: vec![Structure::Element { page: 0, layer: 2, index: 0 }] };
    let options = Options { structure: vec![figure, Structure::Group { tag: Tag::P.into(), children: logical }], ..base_options()?.clone() };
    let document = author(NEVec::try_from_vec(body).ok_or(Location::caller())?, &options)?;
    let independent = pdf_oxide::PdfDocument::from_bytes(document.bytes().to_vec())?;
    let extracted = [0, 1].try_map(|index| independent.extract_text(index))?;
    assert_eq!(document.page_count(), 2);
    assert_eq!(extracted.join(" ").split_whitespace().collect::<Vec<_>>(), content.split_whitespace().collect::<Vec<_>>());
    assert!(extracted[0].contains("Les océans") && !extracted[0].contains("L’été arrive"));
    assert!(extracted[1].contains("L’été arrive") && extracted[1].contains("À demain"));

    let tree = independent.structure_tree()?.ok_or(Location::caller())?;
    let root = tree.root_elements.first().ok_or(Location::caller())?;
    let paragraph = root
        .children
        .iter()
        .find_map(|child| match child {
            StructChild::StructElem(element) if element.struct_type == StructType::P => Some(element),
            _ => None,
        })
        .ok_or(Location::caller())?;
    assert_eq!(paragraph.children.len(), count);
    let spanned = paragraph
        .children
        .iter()
        .map(|child| match child {
            StructChild::MarkedContentRef { page, .. } => Ok(*page),
            _ => Err(Location::caller()),
        })
        .collect::<Result<BTreeSet<_>, _>>()?;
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
