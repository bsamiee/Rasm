use core::iter;
use std::sync::Arc;

use itertools::{Either, Itertools as _};
use kurbo::{Affine, Point, Rect, Size};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _, nev};
use office_oxide::core::units::{Emu, Twip};
use office_oxide::{DocumentFormat, DocumentIR, ir};
use rasm_drafting::DraftingError;
use rasm_drafting::text::{Lettering, Typesetter};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::text::{Baseline, GlyphRun, Text};
use rasm_drawing::{Element, Placement, PositiveLength};
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::Length;
use uom::si::length::point_computer;

use crate::authoring::layout::{Regions, paginate, paragraph};
use crate::authoring::{Options, author};
use crate::{Document, PdfError, Subject};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn text(typesetter: &mut Typesetter, lettering: &Lettering, options: &Options, source: DocumentIR, [orphans, widows]: [usize; 2]) -> Result<Document, PdfError> {
    let unit = PositiveLength::try_new(Length::new::<point_computer>(1.0))?;
    let points = |twips| f64::from(twips) / f64::from(Twip::PER_PT);
    let mut pages = Vec::new();
    source.sections.into_iter().filter(|section| !section.hidden).try_for_each(|section| {
        let setup = section.page_setup.unwrap_or_default();
        let size = Size::new(points(setup.width_twips), points(setup.height_twips));
        let body = match source.metadata.format {
            DocumentFormat::Ppt | DocumentFormat::Pptx => size.to_rect(),
            _ => Rect::new(points(setup.margin_left_twips), points(setup.margin_top_twips), size.width - points(setup.margin_right_twips), size.height - points(setup.margin_bottom_twips)),
        };
        let regions = Regions::new(body.size(), nev![body.origin()])?;
        let name: Arc<str> = section.title.map_or_else(|| Arc::from(source.metadata.format.extension()), Arc::from);

        let groups = iter::once(ir::Element::PageBreak)
            .chain(section.elements)
            .scan((0, false), |(page, occupied), element| {
                let before = match &element {
                    ir::Element::Heading(heading) => heading.page_break_before,
                    ir::Element::Paragraph(text) => text.page_break_before,
                    _ => false,
                };
                let boundary = matches!(element, ir::Element::PageBreak);
                *page += usize::from(boundary || before && *occupied);
                *occupied = !boundary;
                Some((*page, element))
            })
            .chunk_by(|(page, _)| *page);

        groups.into_iter().try_for_each(|(_, group)| {
            let blocks = group.map(|(_, element)| element).filter(|element| !matches!(element, ir::Element::PageBreak | ir::Element::Image(_) | ir::Element::Endnote(_)));
            let sheets = transcribe(typesetter, lettering, &regions, pages.len(), blocks, [orphans, widows])?;
            pages.extend(sheets.into_iter().map(|elements| Page { size, unit, layers: vec![Layer { name: name.clone(), elements, .. }], .. }));
            Ok::<_, PdfError>(())
        })
    })?;
    author(NEVec::try_from_vec(pages).ok_or(PdfError::NoVisiblePages)?, options)
}

fn transcribe(
    typesetter: &mut Typesetter,
    lettering: &Lettering,
    regions: &Regions,
    first: usize,
    elements: impl Iterator<Item = ir::Element>,
    line_limits: [usize; 2],
) -> Result<Vec<Vec<Element>>, PdfError> {
    let (frames, flow): (Vec<_>, Vec<_>) = elements.partition_map(|element| match &element {
        ir::Element::TextBox(ir::TextBox { x_emu: Some(left), y_emu: Some(top), .. }) => Either::Left((Point::new(Emu(*left).to_pt(), Emu(*top).to_pt()), element)),
        ir::Element::Heading(ir::Heading { frame_position: Some(frame), .. }) | ir::Element::Paragraph(ir::Paragraph { frame_position: Some(frame), .. }) =>
            Either::Left((Point::new(Twip(frame.x_twips).to_pt(), Twip(frame.y_twips).to_pt()), element)),
        _ => Either::Right(element),
    });

    let paragraph_text = |blocks: Vec<ir::Element>, placement, max_advance| {
        let content = match &blocks {
            [ir::Element::Heading(heading)] => ir::inline_to_text(&heading.content),
            [ir::Element::Paragraph(paragraph)] => ir::inline_to_text(&paragraph.content),
            _ => DocumentIR { sections: vec![ir::Section { elements: blocks, ..ir::Section::default() }], ..DocumentIR::default() }.plain_text(),
        };
        Text {
            content: content.replace('\t', " ").into(),
            placement,
            max_advance,
            baseline: Baseline::Top,
            family: lettering.family.clone(),
            size: lettering.size,
            weight: lettering.weight,
            style: lettering.style,
            width: lettering.width,
            features: lettering.features.clone(),
            line_height: lettering.line_height,
            ..
        }
    };
    let failure = |text: Arc<str>| {
        move |errors: NEVec<DraftingError>| PdfError::Refused(errors.into_nonempty_iter().map(|source| (Subject::Page(first), PdfError::Typesetting { text: text.clone(), source })).collect())
    };
    let glyph = |run: GlyphRun| Element::Glyphs { run, color: lettering.color.clone(), opacity: lettering.opacity };

    let anchored = frames
        .into_iter()
        .map(|(point, element)| {
            let frame = paragraph_text(vec![element], Placement::try_new(Affine::translate(point.to_vec2()))?, None);
            let block = typesetter.typeset(&frame).map_err(failure(frame.content.clone()))?;
            Ok::<_, PdfError>(block.runs.into_iter().map(glyph))
        })
        .flatten_ok()
        .collect::<Result<Vec<_>, _>>()?;

    let body = paragraph_text(flow, Placement::default(), Some(PositiveFinite::new(regions.size.width)?));
    let sheets = match body.content.as_ref() {
        "" => vec![Vec::new()],
        _ => {
            let locate = failure(body.content.clone());
            paginate(regions, paragraph(typesetter, body, line_limits).map_err(locate)?)?
        }
    };

    iter::zip(sheets, iter::once(anchored).chain(iter::repeat_with(Vec::new)))
        .enumerate()
        .map(|(offset, (lines, fixed))| {
            let placed = lines.into_iter().map(|line| line.into_elements(|runs| runs.into_iter().map(glyph).collect())).flatten_ok();
            iter::chain(fixed.into_iter().map(Ok), placed).collect::<Result<_, _>>().map_err(Subject::Page(first + offset).located()).map_err(PdfError::from)
        })
        .collect()
}
