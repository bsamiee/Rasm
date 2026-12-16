use core::array;
use std::collections::{BTreeSet, HashMap};

use color::{OpaqueColor, Srgb};
use enum_map::EnumMap;
use hayro_syntax::object::dict::keys::{CALGRAY, CALRGB, CMYK, COLORSPACE, CONTENTS, DEVICE_CMYK, DEVICE_GRAY, DEVICE_N, DEVICE_RGB, G, ICC_BASED, N, RESOURCES, RGB, SEPARATION};
use krilla::SerializeSettings;
use krilla::blend::BlendMode;
use krilla::configure::{ConfigurationBuilder, PdfVersion};
use krilla::geom::Size;
use krilla::page::PageSettings;
use krilla::pdf::PdfDocument;
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId};
use nonempty_collections::NEVec;
use strum::VariantArray as _;
use validated::Validated;

use crate::{Document, PdfError, Subject};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mixing {
    Additive,
    Subtractive,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, enum_map::Enum, strum::VariantArray)]
enum Painting {
    Fill,
    Stroke,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, strum::EnumString, strum::IntoStaticStr)]
enum Operator {
    #[strum(serialize = "q")]
    Save,
    #[strum(serialize = "Q")]
    Restore,
    #[strum(to_string = "rg", serialize = "g")]
    FillAdditive,
    #[strum(to_string = "RG", serialize = "G")]
    StrokeAdditive,
    #[strum(serialize = "k")]
    FillSubtractive,
    #[strum(serialize = "K")]
    StrokeSubtractive,
    #[strum(serialize = "cs")]
    FillSpace,
    #[strum(serialize = "CS")]
    StrokeSpace,
    #[strum(serialize = "sc", serialize = "scn")]
    FillColor,
    #[strum(serialize = "SC", serialize = "SCN")]
    StrokeColor,
}

// --- [MODELS] --------------------------------------------------------------------------

enum Painted {
    Page(ObjectId),
    Form(ObjectId),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn overlay(earlier: &Document, later: &Document, pairs: impl IntoIterator<Item = (usize, usize)>, colors: [OpaqueColor<Srgb>; 2]) -> Result<Document, PdfError> {
    let sized = |document: &Document, index: usize| Validated::from(crate::page(document, index).and_then(|sheet| crate::extent(crate::frame(sheet).1)).map_err(|error| (Subject::Page(index), error)));
    let sheets = pairs
        .into_iter()
        .map(|(before, after)| sized(earlier, before).map2(sized(later, after), |first, second| [(before, first), (after, second)]))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)?;
    let [before, after] = array::from_fn(|part| {
        Validated::from(
            try bikeshed Result<PdfDocument, PdfError> {
                let wanted = sheets.iter().map(|sides| sides[part].0).collect::<BTreeSet<_>>();
                let mut structure = crate::structure([earlier, later][part])?;
                let pages = structure.page_iter().collect::<Vec<_>>();
                wanted.range(pages.len()..).next().map_or(Ok(()), |&index| Err(PdfError::Page { index, count: pages.len() }))?;
                let held = wanted
                    .into_iter()
                    .map(|index| pages[index])
                    .map(|sheet| {
                        let (own, inherited) = structure.get_page_resources(sheet)?;
                        inherited.into_iter().rev().map(|id| structure.get_dictionary(id)).chain(own.map(Ok)).collect::<Result<Vec<_>, _>>().map(|resources| (sheet, resources))
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                let found = held.iter().flat_map(|(_, resources)| resources).try_fold(imbl::OrdSet::new(), |found, resources| super::forms(&structure, resources, found))?;
                let painted = held
                    .iter()
                    .map(|(sheet, resources)| {
                        structure
                            .get_dictionary(*sheet)?
                            .has(CONTENTS)
                            .then(|| repainted(colors[part], &structure, Painted::Page(*sheet), resources, structure.get_and_decode_page_content(*sheet)?.operations))
                            .transpose()
                    })
                    .filter_map(Result::transpose)
                    .chain(found.into_iter().map(|form| {
                        let stream = structure.get_object(form)?.as_stream()?;
                        repainted(
                            colors[part],
                            &structure,
                            Painted::Form(form),
                            crate::nested(&structure, &stream.dict, &[RESOURCES])?.as_slice(),
                            Content::decode(&stream.decompressed_content()?)?.operations,
                        )
                    }))
                    .collect::<Result<Vec<_>, _>>()?;
                painted.into_iter().try_for_each(|(target, content)| match target {
                    Painted::Page(sheet) => structure.change_page_content(sheet, content),
                    Painted::Form(form) => structure.get_object_mut(form).and_then(Object::as_stream_mut).map(|stream| stream.set_plain_content(content)),
                })?;
                crate::embedded(&crate::saved(structure)?)?
            }
            .map_err(|error| (Subject::Part(part), error)),
        )
    });
    let [before, after] = before.map2(after, |before, after| [before, after]).ok().map_err(PdfError::Refused)?;
    let version = match earlier.version().max(later.version()) {
        hayro_syntax::PdfVersion::Pdf20 => PdfVersion::Pdf20,
        _ => PdfVersion::default(),
    };
    let configuration = ConfigurationBuilder::new().with_version(version).finish().map_err(PdfError::Configuration)?;
    let mut canvas = krilla::Document::new_with(SerializeSettings { configuration, enable_tagging: false, ..SerializeSettings::default() });
    sheets.into_iter().for_each(|[(earlier_page, earlier_size), (later_page, later_size)]| {
        let paper = Size::from_wh(earlier_size.width().max(later_size.width()), earlier_size.height().max(later_size.height())).unwrap_or(later_size);
        let mut sheet = canvas.start_page_with(PageSettings::new(paper));
        let mut surface = sheet.surface();
        surface.draw_pdf_page(&before, earlier_size, earlier_page);
        surface.push_blend_mode(BlendMode::Multiply);
        surface.draw_pdf_page(&after, later_size, later_page);
        surface.pop();
    });
    Document::new(canvas.finish()?, None)
}

fn repainted(color: OpaqueColor<Srgb>, structure: &lopdf::Document, target: Painted, resources: &[&Dictionary], operations: Vec<Operation>) -> Result<(Painted, Vec<u8>), lopdf::Error> {
    const fn family(name: &[u8]) -> Option<Mixing> {
        match name {
            DEVICE_GRAY | DEVICE_RGB | G | RGB | CALGRAY | CALRGB => Some(Mixing::Additive),
            DEVICE_CMYK | CMYK | SEPARATION | DEVICE_N => Some(Mixing::Subtractive),
            _ => None,
        }
    }
    let painted = |painting: Painting, paint: OpaqueColor<Srgb>| {
        Operation::new(
            match painting {
                Painting::Fill => Operator::FillAdditive,
                Painting::Stroke => Operator::StrokeAdditive,
            }
            .into(),
            paint.components.map(Object::from).into(),
        )
    };
    let spaces = itertools::Itertools::flatten_ok(resources.iter().map(|held| crate::nested(structure, held, &[COLORSPACE]).map(|found| found.into_iter().flat_map(Dictionary::iter))))
        .map(|entry| {
            let (name, space) = entry?;
            let mixing = match structure.dereference(space)?.1 {
                Object::Array([Object::Name(named), profile]) if named.as_slice() == ICC_BASED => match structure.dereference(profile)?.1.as_stream()?.dict.get(N)?.as_i64()? {
                    1 | 3 => Some(Mixing::Additive),
                    4 => Some(Mixing::Subtractive),
                    _ => None,
                },
                Object::Name(named) | Object::Array([Object::Name(named), ..]) => family(named),
                _ => None,
            };
            Ok::<_, lopdf::Error>((name.as_slice(), mixing))
        })
        .collect::<Result<HashMap<_, _>, _>>()?;
    let named = |operands: &[Object]| match operands {
        [Object::Name(name)] => match (name.as_slice(), spaces.get(name.as_slice())) {
            (DEVICE_GRAY | DEVICE_RGB | DEVICE_CMYK, _) | (_, None) => family(name),
            (_, Some(&mixing)) => mixing,
        },
        _ => None,
    };
    let recoded = operations.into_iter().scan(NEVec::new(EnumMap::from_fn(|_| family(DEVICE_GRAY))), |states, operation| {
        let held = *states.last();
        let selected = match operation.operator.parse() {
            Ok(Operator::Save) => {
                states.push(held);
                None
            }
            Ok(Operator::Restore) => {
                _ = states.pop();
                None
            }
            Ok(Operator::FillAdditive) => Some((Painting::Fill, Some(Mixing::Additive))),
            Ok(Operator::StrokeAdditive) => Some((Painting::Stroke, Some(Mixing::Additive))),
            Ok(Operator::FillSubtractive) => Some((Painting::Fill, Some(Mixing::Subtractive))),
            Ok(Operator::StrokeSubtractive) => Some((Painting::Stroke, Some(Mixing::Subtractive))),
            Ok(Operator::FillSpace) => Some((Painting::Fill, named(&operation.operands))),
            Ok(Operator::StrokeSpace) => Some((Painting::Stroke, named(&operation.operands))),
            Ok(Operator::FillColor) => Some((Painting::Fill, held[Painting::Fill])),
            Ok(Operator::StrokeColor) => Some((Painting::Stroke, held[Painting::Stroke])),
            Err(strum::ParseError::VariantNotFound) => None,
        };
        Some(match selected {
            Some((painting, mixing)) => {
                states.last_mut()[painting] = mixing;
                let paper = |operand: &Object| match (mixing, operand.as_float_f64()) {
                    (Some(Mixing::Additive), Ok(1.0..)) | (Some(Mixing::Subtractive), Ok(..=0.0)) => true,
                    (Some(Mixing::Additive | Mixing::Subtractive) | None, _) => false,
                };
                let shade = match operation.operands.as_slice() {
                    operands @ [_, ..] if operands.iter().all(paper) => OpaqueColor::WHITE,
                    _ => color,
                };
                painted(painting, shade)
            }
            None => operation,
        })
    });
    let leading = match target {
        Painted::Page(_) => Painting::VARIANTS,
        Painted::Form(_) => &[],
    };
    Content { operations: leading.iter().map(|&painting| painted(painting, color)).chain(recoded).collect::<Vec<_>>() }.encode().map(|content| (target, content))
}
