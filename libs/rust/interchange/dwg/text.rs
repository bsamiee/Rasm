use core::iter;
use core::range::Range;
use std::borrow::Cow;
use std::collections::BTreeSet;
use std::sync::Arc;

use acadrust::entities::mtext_format::{MTextDocument, MTextFont, MTextParagraph, MTextSpan, SpanProperties, StackingData, parse_mtext, parse_plain_text};
use acadrust::entities::{AttachmentPoint, EntityType, MText, Text, TextHorizontalAlignment, TextVerticalAlignment};
use acadrust::tables::{Table, TextStyle};
use acadrust::types::{Color, Matrix3, Vector3};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use parlance::{FontFamily, FontFamilyName};
use rasm_drawing::Placement;
use rasm_drawing::regions::Region;
use rasm_drawing::text::{Anchor, Baseline, FontStyle, FontWeight, Span};
use typed_floats::InvalidNumber;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::curves::ocs;
use crate::{CadError, NOISE, Refusal, Subject};

// --- [MODELS] --------------------------------------------------------------------------

pub(crate) struct Lettering {
    pub(crate) text: rasm_drawing::text::Text,
    pub(crate) background: Option<(Region, Color)>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn lifted(
    entity: Either<&Text, &MText>,
    styles: &Table<TextStyle>,
    families: &[FontFamilyName<'static>],
    frame: Affine,
    tolerance: StrictlyPositiveFinite,
    subject: &Subject,
) -> Result<Lettering, NEVec<CadError>> {
    let weighted = |bold: bool| if bold { const { FontWeight::try_new(parlance::FontWeight::BOLD.value()).ok().unwrap() } } else { FontWeight::NORMAL };
    let slanted = |italic: bool| if italic { FontStyle::Italic } else { FontStyle::Normal };
    let refused = |reason| CadError::Refused { subject: subject.clone(), reason };
    let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
    let typeface = |style: Option<&TextStyle>, height: f64| -> Result<(StrictlyPositiveFinite, FontFamily<'static>, FontWeight, FontStyle), CadError> {
        const ITALIC: i32 = 0x0100_0000;
        const BOLD: i32 = 0x0200_0000;
        let flagged = |bit: i32| style.is_some_and(|style| style.true_type_font_flags & bit != 0);
        StrictlyPositiveFinite::new(Some(height).filter(|&stated| stated > 0.0).or_else(|| style.map(|style| style.height)).unwrap_or_default())
            .map(|size| {
                let face = style.map(|style| style.true_type_font.trim()).filter(|face| !face.is_empty()).map(|face| FontFamilyName::Named(Cow::Owned(face.to_owned())));
                (size, FontFamily::List(iter::chain(face, families.iter().cloned()).collect()), weighted(flagged(BOLD)), slanted(flagged(ITALIC)))
            })
            .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| refused(Refusal::Height))
    };
    let align = |vertical: TextVerticalAlignment, size: StrictlyPositiveFinite| match vertical {
        TextVerticalAlignment::Baseline => (Baseline::Alphabetic, Affine::IDENTITY),
        TextVerticalAlignment::Bottom => (Baseline::Bottom, Affine::IDENTITY),
        TextVerticalAlignment::Middle => (Baseline::Middle, Affine::IDENTITY),
        TextVerticalAlignment::Top => (Baseline::Alphabetic, Affine::translate((0.0, -size.get()))),
    };
    let single = |text: &Text| -> Result<rasm_drawing::text::Text, CadError> {
        let (size, family, weight, style) = typeface(styles.get(&text.style), text.height)?;
        let planar = |vector: Vector3| Point::new(vector.x, vector.y);
        let first = planar(text.insertion_point);
        let (anchor, vertical) = match text.horizontal_alignment {
            TextHorizontalAlignment::Left => (Anchor::Start, text.vertical_alignment),
            TextHorizontalAlignment::Center | TextHorizontalAlignment::Aligned | TextHorizontalAlignment::Fit => (Anchor::Middle, text.vertical_alignment),
            TextHorizontalAlignment::Right => (Anchor::End, text.vertical_alignment),
            TextHorizontalAlignment::Middle => (Anchor::Middle, TextVerticalAlignment::Middle),
        };
        let (position, rotation) = match (text.horizontal_alignment, text.vertical_alignment, text.alignment_point.map(planar)) {
            (TextHorizontalAlignment::Aligned | TextHorizontalAlignment::Fit, _, Some(second)) if second != first => (first.midpoint(second), (second - first).atan2()),
            (TextHorizontalAlignment::Left, TextVerticalAlignment::Baseline, _) | (_, _, None) => (first, text.rotation),
            (_, _, Some(second)) => (second, text.rotation),
        };
        let flipped = |bit: i16| match text.generation_flags & bit {
            0 => 1.0,
            _ => -1.0,
        };
        let (baseline, shift) = align(vertical, size);
        Placement::try_new(
            frame
                * ocs(text.normal, text.insertion_point.z)
                * Affine::translate(position.to_vec2())
                * Affine::rotate(rotation)
                * Affine::scale_non_uniform(flipped(2), flipped(4))
                * Affine::skew(text.oblique_angle.tan(), 0.0)
                * Affine::scale_non_uniform(text.width_factor, 1.0)
                * shift
                * Affine::FLIP_Y,
        )
        .map(|placement| rasm_drawing::text::Text { content: Arc::from(parse_plain_text(&text.value).to_plain_text()), family, size, placement, weight, style, anchor, baseline, .. })
        .map_err(misshapen)
    };
    let multi = |mtext: &MText| -> Result<Lettering, NEVec<CadError>> {
        let entry = styles.get(&mtext.style);
        let (size, family, weight, style) = typeface(entry, mtext.height)?;
        let MTextDocument { paragraphs } = parse_mtext(&mtext.value, true);
        let properties = || paragraphs.iter().flat_map(|paragraph| &paragraph.spans).map(|span| &span.properties);
        let widening = entry.map(|found| found.width_factor).filter(|&factor| factor > 0.0).unwrap_or(1.0) * properties().map(|span| span.width_factor.unwrap_or(1.0)).all_equal_value().unwrap_or(1.0);
        let oblique = properties().map(|span| span.oblique_angle.unwrap_or_default()).all_equal_value().unwrap_or_default().to_radians();
        let (anchor, vertical) = match mtext.attachment_point {
            AttachmentPoint::TopLeft => (Anchor::Start, TextVerticalAlignment::Top),
            AttachmentPoint::TopCenter => (Anchor::Middle, TextVerticalAlignment::Top),
            AttachmentPoint::TopRight => (Anchor::End, TextVerticalAlignment::Top),
            AttachmentPoint::MiddleLeft => (Anchor::Start, TextVerticalAlignment::Middle),
            AttachmentPoint::MiddleCenter => (Anchor::Middle, TextVerticalAlignment::Middle),
            AttachmentPoint::MiddleRight => (Anchor::End, TextVerticalAlignment::Middle),
            AttachmentPoint::BottomLeft => (Anchor::Start, TextVerticalAlignment::Bottom),
            AttachmentPoint::BottomCenter => (Anchor::Middle, TextVerticalAlignment::Bottom),
            AttachmentPoint::BottomRight => (Anchor::End, TextVerticalAlignment::Bottom),
        };
        let (baseline, shift) = align(vertical, size);
        let direction = mtext.dwg_x_direction.unwrap_or_else(|| Vector3::new(mtext.rotation.cos(), mtext.rotation.sin(), 0.0));
        let Matrix3 { m: [[x_x, y_x, _], [x_y, y_y, _], [x_z, y_z, _]] } = Matrix3::arbitrary_axis(mtext.normal);
        let angle = direction.dot(&Vector3::new(y_x, y_y, y_z)).atan2(direction.dot(&Vector3::new(x_x, x_y, x_z)));
        let plane = frame * Affine::translate((mtext.insertion_point.x, mtext.insertion_point.y)) * ocs(mtext.normal, 0.0) * Affine::rotate(angle);
        let (mut content, mut spans) = (String::with_capacity(mtext.value.len()), Vec::new());
        paragraphs
            .into_iter()
            .enumerate()
            .flat_map(|(index, paragraph)| {
                iter::chain(
                    (index > 0).then_some((Cow::Borrowed("\n"), None)),
                    paragraph.spans.into_iter().map(|span| (Cow::Owned(span.stacking.as_ref().map_or(span.text, StackingData::to_plain_text)), span.properties.font)),
                )
            })
            .for_each(|(piece, font)| {
                let start = content.len();
                content.push_str(&piece);
                spans.extend(font.filter(|font| font.bold_explicit || font.italic_explicit).map(|font| Span {
                    range: Range { start, end: content.len() },
                    weight: font.bold_explicit.then_some(weighted(font.bold)),
                    style: font.italic_explicit.then_some(slanted(font.italic)),
                    ..
                }));
            });
        let fill = match (mtext.background_fill_flags & 2, mtext.background_fill_flags & 1) {
            (0, 0) => None,
            (0, _) => Some(mtext.background_color),
            _ => Some(Color::from_rgb(u8::MAX, u8::MAX, u8::MAX)),
        };
        let wide = [mtext.rectangle_width, mtext.extents_width].into_iter().find(|&extent| extent > 0.0);
        let tall = iter::chain([mtext.extents_height], mtext.rectangle_height).find(|&extent| extent > 0.0);
        let widthless = |(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| refused(Refusal::Unsupported);
        let background = fill
            .zip(wide.zip(tall))
            .map(|(color, (wide, tall))| {
                let margin = (mtext.background_scale - 1.0) * size.get();
                let share = match anchor {
                    Anchor::Start => 0.0,
                    Anchor::Middle => 0.5,
                    Anchor::End => 1.0,
                };
                let left = -wide * share;
                let top = match vertical {
                    TextVerticalAlignment::Baseline | TextVerticalAlignment::Top => 0.0,
                    TextVerticalAlignment::Middle => tall / 2.0,
                    TextVerticalAlignment::Bottom => tall,
                };
                Region::new(plane * Rect::new(left - margin, top - tall - margin, left + wide + margin, top + margin).to_path(tolerance.get()), FillRule::NonZero, tolerance)
                    .map(|region| (region, color))
            })
            .transpose()
            .map_err(misshapen);
        Validated::from(background)
            .map4(
                Validated::from(Placement::try_new(plane * Affine::skew(oblique.tan(), 0.0) * Affine::scale_non_uniform(widening, 1.0) * shift * Affine::FLIP_Y).map_err(misshapen)),
                Validated::from(Some(mtext.rectangle_width / widening).filter(|&advance| advance > 0.0).map(PositiveFinite::new).transpose().map_err(widthless)),
                Validated::from(Some(mtext.line_spacing_factor).filter(|&factor| factor > 0.0).map(|factor| PositiveFinite::new(size.get() * factor * 5.0 / 3.0)).transpose().map_err(widthless)),
                |background, placement, max_advance, line_height| Lettering {
                    text: rasm_drawing::text::Text { content: content.into(), family, size, placement, weight, style, anchor, baseline, max_advance, line_height, spans, .. },
                    background,
                },
            )
            .ok()
    };
    entity.either(|text| single(text).map(|text| Lettering { text, background: None }).map_err(NEVec::new), multi)
}

#[must_use]
pub(crate) fn written(text: &rasm_drawing::text::Text, frame: Affine) -> (EntityType, TextStyle) {
    let local = frame * *text.placement * Affine::FLIP_Y;
    let [x_x, x_y, y_x, y_y, origin_x, origin_y] = local.as_coeffs();
    let (axis, rise, origin) = (Vec2::new(x_x, x_y), Vec2::new(y_x, y_y), Point::new(origin_x, origin_y));
    let determinant = local.determinant();
    let (area, mirrored, orientation) = (determinant.abs(), determinant.is_sign_negative(), 1.0_f64.copysign(determinant));
    let (scale, width, slant) = (area / axis.hypot(), axis.hypot2() / area, axis.dot(rise) / area);
    let size = text.size.get();
    let face = match &text.family {
        FontFamily::Source(source) => FontFamilyName::parse(source).map(FontFamilyName::into_owned),
        FontFamily::Single(name) => Some(name.clone()),
        FontFamily::List(names) => names.first().cloned(),
    };
    let style = match face {
        Some(FontFamilyName::Named(face)) => TextStyle { font_file: String::new(), ..TextStyle::with_truetype(face.clone(), face) },
        Some(FontFamilyName::Generic(_)) | None => TextStyle::standard(),
    };
    let properties = |range: Range<usize>| {
        let covering = || text.spans.iter().rev().filter(move |span| span.range.start <= range.start && range.end <= span.range.end);
        let bold = parlance::FontWeight::from(covering().find_map(|span| span.weight).unwrap_or(text.weight)) > parlance::FontWeight::MEDIUM;
        let italic = !matches!(covering().find_map(|span| span.style).unwrap_or(text.style), FontStyle::Normal);
        SpanProperties {
            font: (bold || italic).then(|| MTextFont::with_flags(style.true_type_font.clone(), bold, italic)),
            width_factor: Some(width).filter(|&factor| !almost::equal_with(factor, 1.0, NOISE)),
            oblique_angle: Some(slant.atan().to_degrees()).filter(|&angle| !almost::zero_with(angle, NOISE)),
            ..SpanProperties::default()
        }
    };
    let content = &*text.content;
    let cuts = text.spans.iter().flat_map(|span| [span.range.start, span.range.end]).filter(|&cut| content.is_char_boundary(cut)).collect::<BTreeSet<_>>();
    let paragraphs = content
        .split('\n')
        .filter_map(|line| content.substr_range(line))
        .map(|Range { start: begin, end }| MTextParagraph {
            spans: iter::chain([begin], cuts.range(begin..end).copied().filter(|&cut| cut > begin))
                .chain([end])
                .tuple_windows()
                .filter_map(|(low, high)| content.get(low..high).filter(|piece| !piece.is_empty()).map(|piece| MTextSpan::new(piece, properties(Range { start: low, end: high }))))
                .collect(),
            ..MTextParagraph::new()
        })
        .collect::<Vec<_>>();
    let entity = match (paragraphs.as_slice(), text.max_advance) {
        ([paragraph], None) if paragraph.spans.iter().all(|span| span.properties.font.is_none()) => {
            let horizontal = match text.anchor {
                Anchor::Start => TextHorizontalAlignment::Left,
                Anchor::Middle => TextHorizontalAlignment::Center,
                Anchor::End => TextHorizontalAlignment::Right,
            };
            let vertical = match text.baseline {
                Baseline::Top => TextVerticalAlignment::Top,
                Baseline::Middle => TextVerticalAlignment::Middle,
                Baseline::Alphabetic => TextVerticalAlignment::Baseline,
                Baseline::Bottom => TextVerticalAlignment::Bottom,
            };
            let insertion = Vector3::new(origin.x, origin.y, 0.0);
            EntityType::Text(Text {
                value: content.to_owned(),
                insertion_point: insertion,
                alignment_point: (!matches!((horizontal, vertical), (TextHorizontalAlignment::Left, TextVerticalAlignment::Baseline))).then_some(insertion),
                height: size * scale,
                rotation: (axis * orientation).atan2(),
                width_factor: width,
                oblique_angle: slant.atan(),
                style: style.name.clone(),
                horizontal_alignment: horizontal,
                vertical_alignment: vertical,
                generation_flags: 2 * i16::from(mirrored),
                ..Text::new()
            })
        }
        _ => {
            let insertion = match text.baseline {
                Baseline::Alphabetic => local * Point::new(0.0, size),
                Baseline::Top | Baseline::Middle | Baseline::Bottom => origin,
            };
            let direction = axis.normalize();
            EntityType::MText(Box::new(MText {
                value: MTextDocument { paragraphs }.to_mtext_string(),
                insertion_point: Vector3::new(insertion.x, insertion.y, 0.0),
                height: size * scale,
                rectangle_width: text.max_advance.map_or_default(|advance| advance.get() * axis.hypot()),
                rotation: axis.atan2(),
                dwg_x_direction: Some(Vector3::new(direction.x, direction.y, 0.0)),
                style: style.name.clone(),
                attachment_point: match (text.baseline, text.anchor) {
                    (Baseline::Top | Baseline::Alphabetic, Anchor::Start) => AttachmentPoint::TopLeft,
                    (Baseline::Top | Baseline::Alphabetic, Anchor::Middle) => AttachmentPoint::TopCenter,
                    (Baseline::Top | Baseline::Alphabetic, Anchor::End) => AttachmentPoint::TopRight,
                    (Baseline::Middle, Anchor::Start) => AttachmentPoint::MiddleLeft,
                    (Baseline::Middle, Anchor::Middle) => AttachmentPoint::MiddleCenter,
                    (Baseline::Middle, Anchor::End) => AttachmentPoint::MiddleRight,
                    (Baseline::Bottom, Anchor::Start) => AttachmentPoint::BottomLeft,
                    (Baseline::Bottom, Anchor::Middle) => AttachmentPoint::BottomCenter,
                    (Baseline::Bottom, Anchor::End) => AttachmentPoint::BottomRight,
                },
                line_spacing_factor: text.line_height.map_or(1.0, |pitch| pitch.get() * 3.0 / (size * 5.0)),
                normal: Vector3::new(0.0, 0.0, orientation),
                ..MText::new()
            }))
        }
    };
    (entity, style)
}
