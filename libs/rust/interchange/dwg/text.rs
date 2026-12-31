use core::iter;
use core::range::Range;
use std::borrow::Cow;
use std::collections::BTreeSet;
use std::sync::Arc;

use acadrust::entities::mtext_format::{MTextDocument, MTextFont, MTextLineSpacing, MTextParagraph, MTextSpan, SpanProperties, StackingData, parse_mtext, parse_plain_text};
use acadrust::entities::{AttachmentPoint, EntityType, MText, Text, TextHorizontalAlignment, TextVerticalAlignment};
use acadrust::tables::{Table, TextStyle};
use acadrust::types::{Color, Matrix3, Transform, Vector3};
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

use crate::curves::{NOISE, ocs, plane, point};
use crate::{CadError, Refusal, Subject};

// --- [VALUES] --------------------------------------------------------------------------

const ATTACHMENTS: [(AttachmentPoint, Anchor, TextVerticalAlignment); 9] = [
    (AttachmentPoint::TopLeft, Anchor::Start, TextVerticalAlignment::Top),
    (AttachmentPoint::TopCenter, Anchor::Middle, TextVerticalAlignment::Top),
    (AttachmentPoint::TopRight, Anchor::End, TextVerticalAlignment::Top),
    (AttachmentPoint::MiddleLeft, Anchor::Start, TextVerticalAlignment::Middle),
    (AttachmentPoint::MiddleCenter, Anchor::Middle, TextVerticalAlignment::Middle),
    (AttachmentPoint::MiddleRight, Anchor::End, TextVerticalAlignment::Middle),
    (AttachmentPoint::BottomLeft, Anchor::Start, TextVerticalAlignment::Bottom),
    (AttachmentPoint::BottomCenter, Anchor::Middle, TextVerticalAlignment::Bottom),
    (AttachmentPoint::BottomRight, Anchor::End, TextVerticalAlignment::Bottom),
];

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Lettering {
    pub(crate) text: rasm_drawing::text::Text,
    pub(crate) background: Option<(Region, Color)>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROJECTION]

pub(crate) fn lifted(
    entity: Either<&Text, &MText>,
    styles: &Table<TextStyle>,
    families: &[FontFamilyName<'static>],
    frame: &Transform,
    tolerance: StrictlyPositiveFinite,
    subject: &Subject,
) -> Result<Lettering, NEVec<CadError>> {
    const ITALIC: i32 = 0x0100_0000;
    const BOLD: i32 = 0x0200_0000;

    let weighted = |bold: bool| if bold { const { FontWeight::try_new(parlance::FontWeight::BOLD.value()).ok().unwrap() } } else { FontWeight::NORMAL };
    let slanted = |italic: bool| if italic { FontStyle::Italic } else { FontStyle::Normal };
    let refused = |reason| CadError::Refused { subject: subject.clone(), reason };
    let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
    let (style_name, height) = entity.either(|text| (&text.style, text.height), |mtext| (&mtext.style, mtext.height));
    let entry = styles.get(style_name);
    let flagged = |bit: i32| entry.is_some_and(|style| style.true_type_font_flags & bit != 0);
    let (weight, style) = (weighted(flagged(BOLD)), slanted(flagged(ITALIC)));
    let size = StrictlyPositiveFinite::new(Some(height).filter(|&stated| stated > 0.0).or_else(|| entry.map(|found| found.height)).unwrap_or_default())
        .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| refused(Refusal::Height))?;
    let family = |preferred: Option<&str>| {
        let named = |name: &str| FontFamilyName::named(name).into_owned();
        let face = entry.map(|found| found.true_type_font.trim()).filter(|&face| !face.is_empty() && Some(face) != preferred);
        let fallback = families.iter().filter(|name| !matches!(name, FontFamilyName::Named(value) if Some(value.as_ref()) == preferred));
        FontFamily::List(iter::chain(preferred, face).map(named).chain(fallback.cloned()).collect())
    };
    let align = |vertical: TextVerticalAlignment| match vertical {
        TextVerticalAlignment::Baseline => (Baseline::Alphabetic, Affine::IDENTITY),
        TextVerticalAlignment::Bottom => (Baseline::Bottom, Affine::IDENTITY),
        TextVerticalAlignment::Middle => (Baseline::Middle, Affine::IDENTITY),
        TextVerticalAlignment::Top => (Baseline::Alphabetic, Affine::translate((0.0, -size.get()))),
    };

    match entity {
        Either::Left(text) => {
            let first = point(text.insertion_point);
            let (anchor, vertical) = match text.horizontal_alignment {
                TextHorizontalAlignment::Left => (Anchor::Start, text.vertical_alignment),
                TextHorizontalAlignment::Center | TextHorizontalAlignment::Aligned | TextHorizontalAlignment::Fit => (Anchor::Middle, text.vertical_alignment),
                TextHorizontalAlignment::Right => (Anchor::End, text.vertical_alignment),
                TextHorizontalAlignment::Middle => (Anchor::Middle, TextVerticalAlignment::Middle),
            };
            let (position, rotation) = match (text.horizontal_alignment, text.vertical_alignment, text.alignment_point.map(point)) {
                (TextHorizontalAlignment::Aligned | TextHorizontalAlignment::Fit, _, Some(second)) if second != first => (first.midpoint(second), (second - first).atan2()),
                (TextHorizontalAlignment::Left, TextVerticalAlignment::Baseline, _) | (_, _, None) => (first, text.rotation),
                (_, _, Some(second)) => (second, text.rotation),
            };
            let flipped = |bit: i16| match text.generation_flags & bit {
                0 => 1.0,
                _ => -1.0,
            };
            let (baseline, shift) = align(vertical);
            let placement = Placement::try_new(
                ocs(frame, text.normal, text.insertion_point.z)
                    * Affine::translate(position.to_vec2())
                    * Affine::rotate(rotation)
                    * Affine::scale_non_uniform(flipped(2), flipped(4))
                    * Affine::skew(text.oblique_angle.tan(), 0.0)
                    * Affine::scale_non_uniform(text.width_factor, 1.0)
                    * shift
                    * Affine::FLIP_Y,
            )
            .map_err(misshapen)?;
            let text = rasm_drawing::text::Text { content: Arc::from(parse_plain_text(&text.value).to_plain_text()), family: family(None), size, placement, weight, style, anchor, baseline, .. };
            Ok(Lettering { text, background: None })
        }
        Either::Right(mtext) => {
            let MTextDocument { paragraphs } = parse_mtext(&mtext.value, true);
            let properties = || paragraphs.iter().flat_map(|paragraph| &paragraph.spans).map(|span| &span.properties);
            let preferred = properties().map(|span| span.font.as_ref().map(|font| font.name.as_str())).all_equal_value().unwrap_or_default();
            let family = family(preferred.filter(|name| !name.is_empty()));
            let widening =
                entry.map(|found| found.width_factor).filter(|&factor| factor > 0.0).unwrap_or(1.0) * properties().map(|span| span.width_factor.unwrap_or(1.0)).all_equal_value().unwrap_or(1.0);
            let oblique = properties().map(|span| span.oblique_angle.unwrap_or_default()).all_equal_value().unwrap_or_default().to_radians();

            let (_, anchor, vertical) = ATTACHMENTS.into_iter().find(|&(point, ..)| point == mtext.attachment_point).unwrap_or(ATTACHMENTS[0]);
            let (baseline, shift) = align(vertical);
            let direction = mtext.dwg_x_direction.unwrap_or_else(|| Vector3::new(mtext.rotation.cos(), mtext.rotation.sin(), 0.0));
            let direction = Matrix3::arbitrary_axis(mtext.normal).transpose() * direction;
            let angle = direction.y.atan2(direction.x);
            let plane = plane(frame, mtext.normal, mtext.insertion_point) * Affine::rotate(angle);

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
                    Validated::from(
                        Some(mtext.line_spacing_factor)
                            .filter(|&factor| factor > 0.0)
                            .map(|factor| PositiveFinite::new(size.get() * factor * MTextLineSpacing::DEFAULT_PITCH_FACTOR))
                            .transpose()
                            .map_err(widthless),
                    ),
                    |background, placement, max_advance, line_height| Lettering {
                        text: rasm_drawing::text::Text { content: content.into(), family, size, placement, weight, style, anchor, baseline, max_advance, line_height, spans, .. },
                        background,
                    },
                )
                .ok()
        }
    }
}

// --- [AUTHORING]

#[must_use]
pub(crate) fn written(text: &rasm_drawing::text::Text, frame: Affine) -> (EntityType, TextStyle) {
    let local = frame * *text.placement * Affine::FLIP_Y;
    let [x_x, x_y, y_x, y_y, origin_x, origin_y] = local.as_coeffs();
    let (axis, rise, origin) = (Vec2::new(x_x, x_y), Vec2::new(y_x, y_y), Point::new(origin_x, origin_y));
    let length = axis.x.hypot(axis.y);
    let direction = Vec2::new(axis.x / length, axis.y / length);
    let height = direction.cross(rise);
    let (scale, mirrored, orientation) = (height.abs(), height.is_sign_negative(), 1.0_f64.copysign(height));
    let (width, slant) = (length / scale, direction.dot(rise) / scale);
    let size = text.size.get();
    let vertical = match text.baseline {
        Baseline::Top => TextVerticalAlignment::Top,
        Baseline::Middle => TextVerticalAlignment::Middle,
        Baseline::Alphabetic => TextVerticalAlignment::Baseline,
        Baseline::Bottom => TextVerticalAlignment::Bottom,
    };

    let face = match &text.family {
        FontFamily::Source(source) => FontFamilyName::parse(source).map(FontFamilyName::into_owned),
        FontFamily::Single(name) => Some(name.clone()),
        FontFamily::List(names) => names.first().cloned(),
    };
    let style = match face {
        Some(FontFamilyName::Named(face)) => TextStyle { font_file: String::new(), ..TextStyle::with_truetype(face.clone(), face) },
        Some(FontFamilyName::Generic(_)) | None => TextStyle::standard(),
    };

    let typography = |range: Range<usize>| {
        let covering = || text.spans.iter().rev().filter(move |span| span.range.start <= range.start && range.end <= span.range.end);
        (
            parlance::FontWeight::from(covering().find_map(|span| span.weight).unwrap_or(text.weight)) > parlance::FontWeight::MEDIUM,
            !matches!(covering().find_map(|span| span.style).unwrap_or(text.style), FontStyle::Normal),
        )
    };
    let content = &*text.content;
    let cuts = text.spans.iter().flat_map(|span| [span.range.start, span.range.end]).filter(|&cut| content.is_char_boundary(cut)).collect::<BTreeSet<_>>();
    let runs = |Range { start: begin, end }| {
        iter::chain([begin], cuts.range(begin..end).copied().filter(move |&cut| cut > begin))
            .chain([end])
            .tuple_windows()
            .filter_map(move |(low, high)| content.get(low..high).filter(|piece| !piece.is_empty()).map(|piece| (piece, typography(Range { start: low, end: high }))))
    };

    let entity = match text.max_advance {
        None if !content.contains('\n') && runs(Range { start: 0, end: content.len() }).all(|(_, (bold, italic))| !bold && !italic) => {
            let horizontal = match text.anchor {
                Anchor::Start => TextHorizontalAlignment::Left,
                Anchor::Middle => TextHorizontalAlignment::Center,
                Anchor::End => TextHorizontalAlignment::Right,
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
            let width_factor = Some(width).filter(|&factor| !almost::equal_with(factor, 1.0, NOISE));
            let oblique_angle = Some(slant.atan().to_degrees()).filter(|&angle| !almost::zero_with(angle, NOISE));
            let formatted = |(piece, (bold, italic))| {
                let font = (bold || italic).then(|| MTextFont::with_flags(style.true_type_font.clone(), bold, italic));
                MTextSpan::new(piece, SpanProperties { font, width_factor, oblique_angle, ..SpanProperties::default() })
            };
            let paragraphs =
                content.split('\n').filter_map(|line| content.substr_range(line)).map(|line| MTextParagraph { spans: runs(line).map(formatted).collect(), ..MTextParagraph::new() }).collect();
            let (attachment, insertion) = match vertical {
                TextVerticalAlignment::Baseline => (TextVerticalAlignment::Top, local * Point::new(0.0, size)),
                _ => (vertical, origin),
            };
            EntityType::MText(Box::new(MText {
                value: MTextDocument { paragraphs }.to_mtext_string(),
                insertion_point: Vector3::new(insertion.x, insertion.y, 0.0),
                height: size * scale,
                rectangle_width: text.max_advance.map_or_default(|advance| advance.get() * length),
                rotation: axis.atan2(),
                dwg_x_direction: Some(Vector3::new(direction.x, direction.y, 0.0)),
                style: style.name.clone(),
                attachment_point: ATTACHMENTS
                    .into_iter()
                    .find_map(|(point, anchor, alignment)| ((anchor, alignment) == (text.anchor, attachment)).then_some(point))
                    .unwrap_or(AttachmentPoint::TopLeft),
                line_spacing_factor: text.line_height.map_or(1.0, |pitch| pitch.get() / size / MTextLineSpacing::DEFAULT_PITCH_FACTOR),
                normal: Vector3::new(0.0, 0.0, orientation),
                ..MText::new()
            }))
        }
    };
    (entity, style)
}
