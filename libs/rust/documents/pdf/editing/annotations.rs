use core::num::NonZero;
use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet, HashSet};

use hayro_interpret::TransformExt as _;
use hayro_syntax::object::dict::keys::{ANNOT, ANNOTS, AP, AS, BBOX, F, FORM, IRT, MATRIX, N, OC, P, PARENT, POPUP, PROPERTIES, RECT, RESOURCES, STRUCT_PARENT, SUBTYPE, TYPE, WIDGET, XOBJECT};
use hayro_syntax::page::Page;
use kurbo::{Affine, Point, Rect, Vec2};
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::annotation_types::{AnnotationFlags, AnnotationSubtype, Presentation, TextMarkupType};
use pdf_oxide::geometry;
use pdf_oxide::signatures::{DocMdpPermission, certification_permission, count_signatures};
use pdf_oxide::writer::TextMarkupAnnotation;
use validated::Validated;

use crate::document::frame;
use crate::editing::content::{Graphics, Stacking};
use crate::extraction::page_results;
use crate::objects::{entry, nested, page_id, place, resolved};
use crate::placement::{self, Imported, Placement};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Annotation {
    pub object: Option<ObjectId>,
    pub source: pdf_oxide::annotations::Annotation,
    pub transform: Affine,
}

impl Annotation {
    #[must_use]
    pub fn area(&self) -> Option<Rect> { self.source.rect.map(|[left, bottom, right, top]| self.transform.transform_rect_bbox(Rect::new(left, bottom, right, top))) }

    pub fn quads(&self) -> impl Iterator<Item = [Point; 4]> {
        self.source.quad_points.iter().flatten().map(|&[x0, y0, x1, y1, x2, y2, x3, y3]| [(x0, y0), (x1, y1), (x2, y2), (x3, y3)].map(|point| self.transform * Point::from(point)))
    }
}

#[derive(Debug, Clone)]
pub struct Appearance<'source> {
    pub page: usize,
    pub area: Rect,
    pub artwork: Placement<'source>,
    pub attributes: Dictionary,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read(document: &Document, pages: impl IntoIterator<Item = usize>) -> Result<Vec<Vec<Annotation>>, PdfError> {
    page_results(document, pages, |engine, index, page| {
        let transform = frame(page).0;
        let parsed = engine.get_annotations(index)?;
        let native = (!parsed.is_empty()).then(|| engine.get_page(index)).transpose()?;
        let listed = native.as_ref().and_then(pdf_oxide::object::Object::as_dict).and_then(|page| page.get("Annots"))
            .and_then(|list| engine.resolve_object(list).ok());
        let mut seen = HashSet::new();
        let mut objects = listed.as_ref().and_then(pdf_oxide::object::Object::as_array).into_iter().flatten().filter_map(|item| match item {
            pdf_oxide::object::Object::Reference(reference) if seen.insert(*reference) => {
                engine.load_object(*reference).ok().map(|raw| (Some((reference.id, reference.r#gen)), raw))
            }
            pdf_oxide::object::Object::Dictionary(_) => Some((None, item.clone())),
            _ => None,
        });
        Ok(parsed.into_iter().map(|source| {
            let object = objects.find(|(_, raw)| raw.as_dict().is_some_and(|dictionary| source.raw_dict.as_ref() == Some(dictionary))).and_then(|(id, _)| id);
            Annotation { object, source, transform }
        }).collect())
    })?
    .map(|result| result.map_err(Into::into))
    .collect::<Validated<Vec<_>, _>>()
    .ok()
    .map_err(PdfError::Refused)
}

pub fn flatten(document: &Document, pages: impl IntoIterator<Item = usize>, mut selected: impl FnMut(&Annotation) -> bool) -> Result<(Document, Vec<ObjectId>), PdfError> {
    let pages = pages.into_iter().collect::<BTreeSet<_>>();
    let picked = pages.iter().copied().zip(read(document, pages.iter().copied())?).filter_map(|(page, annotations)| {
        let objects = annotations.iter().filter(|annotation| annotation.source.subtype_enum != AnnotationSubtype::Widget && selected(annotation))
            .filter_map(|annotation| annotation.object).collect::<BTreeSet<_>>();
        (!objects.is_empty()).then_some((page, objects))
    }).collect::<BTreeMap<_, _>>();
    bake_selected(document, &picked, |_, _, _| Ok(()))
}

pub fn markup(page: &Page<'_>, kind: TextMarkupType, quads: NEVec<[Point; 4]>) -> Result<TextMarkupAnnotation, PdfError> {
    let transform = frame(page).0.inverse();
    let quads = quads.into_nonempty_iter().map(|quad| quad.map(|point| transform * point)).collect::<NEVec<_>>();
    let origin = quads.first()[0];
    let area = quads.iter().flatten().copied().fold(Rect::from_points(origin, origin), |bounds, point| bounds.union_pt(point));
    let span = |low, high| {
        let start = f64::cast::<f32>(low);
        let end = f64::cast::<f32>(high);
        let start = (f64::from(start) > low).then(|| start.next_down()).unwrap_or(start);
        let end = (f64::from(end) < high).then(|| end.next_up()).unwrap_or(end);
        let extent = end - start;
        (start, (start + extent < end).then(|| extent.next_up()).unwrap_or(extent))
    };
    let (x, width) = span(area.x0, area.x1);
    let (y, height) = span(area.y0, area.y1);
    (quads.iter().flatten().all(|point| point.is_finite()) && [x, y, x + width, y + height].into_iter().all(f32::is_finite) && area.width() > 0.0 && area.height() > 0.0)
        .ok_or(PdfError::Area(area))?;
    Ok(TextMarkupAnnotation::new(
        kind,
        geometry::Rect::new(x, y, width, height),
        quads.into_iter().map(|[first, second, third, fourth]| [first.x, first.y, second.x, second.y, third.x, third.y, fourth.x, fourth.y]).collect(),
    ))
}

pub fn append<'source>(document: &Document, additions: impl IntoIterator<Item = Appearance<'source>>) -> Result<(Document, Vec<ObjectId>), PdfError> {
    let additions = additions.into_iter().collect::<Vec<_>>();
    let permission = (!additions.is_empty()).then(|| annotation_permission(&document.engine()?)).transpose()?.flatten();
    document.revise(|prior, target| {
        let imported = placement::import_pages(target, Some(document), additions.iter().map(|addition| &addition.artwork))?;
        appearance_catalog(prior, target, &imported, permission)?;
        additions.into_iter().map(|addition| placed(target, prior, document, &imported, addition)).collect()
    })
}

pub fn replace_appearance(
    document: &Document,
    page: usize,
    object: ObjectId,
    state: Option<&[u8]>,
    artwork: Placement<'_>,
) -> Result<Document, PdfError> {
    let engine = document.engine()?;
    let permission = annotation_permission(&engine)?;
    document.revise(|prior, target| {
        let sheet = document.page(page)?;
        let page_id = page_id(sheet)?;
        let listed = listed(prior, prior.get_dictionary(page_id)?)?;
        listed.contains(&Object::Reference(object)).then_some(()).ok_or(lopdf::Error::ObjectNotFound(object))?;
        let mut annotation = prior.get_dictionary(object)?.clone();
        let widget = entry(prior, &annotation, SUBTYPE)?.map(Object::as_name).transpose()? == Some(WIDGET);
        widget.then(|| unsigned(&engine)).transpose()?;
        let bounds = dimensions(prior, &annotation, RECT)?.map(bounds).ok_or_else(|| lopdf::Error::DictKey(String::from("Rect")))?;
        let imported = placement::import_pages(target, Some(document), [&artwork])?;
        appearance_catalog(prior, target, &imported, permission)?;
        let replacement = artwork_stream(target, &imported, artwork, frame(sheet).0.inverse(), placement::area(bounds)?)?;
        let mut appearances = nested(prior, &annotation, &[AP])?.cloned().unwrap_or_default();
        let normal = entry(prior, &appearances, N)?;
        let authored = match (normal, state) {
            (Some(Object::Dictionary(states)), state) => {
                let state = state.or(entry(prior, &annotation, AS)?.map(Object::as_name).transpose()?)
                    .or_else(|| states.has(b"Off").then_some(b"Off".as_slice()))
                    .ok_or_else(|| pdf_oxide::Error::InvalidOperation("select a normal appearance state for this annotation".to_owned()))?;
                let mut states = states.clone();
                states.set(state, replacement);
                Object::Dictionary(states)
            }
            (None, Some(state)) => {
                (!annotation.has(AS)).then(|| annotation.set(AS, Object::Name(state.to_vec())));
                Object::Dictionary(dictionary! { state => replacement })
            }
            (Some(_), Some(_)) => return Err(pdf_oxide::Error::InvalidOperation("this annotation uses one normal appearance stream".to_owned()).into()),
            (_, None) => Object::Reference(replacement),
        };
        appearances.set(N, authored);
        annotation.set(AP, appearances);
        target.set_object(object, annotation);
        Ok(())
    }).map(|(document, ())| document)
}

fn annotation_permission(engine: &pdf_oxide::PdfDocument) -> Result<Option<DocMdpPermission>, PdfError> {
    let permission = certification_permission(engine)?;
    match permission {
        None | Some(DocMdpPermission::FormFillAndAnnotate) => Ok(permission),
        Some(permission) => Err(pdf_oxide::Error::InvalidOperation(format!("DocMDP certification P {} does not permit annotation editing", permission.p())).into()),
    }
}

fn appearance_catalog(prior: &lopdf::Document, target: &mut lopdf::Document, imported: &Imported, permission: Option<DocMdpPermission>) -> Result<(), PdfError> {
    match (permission, imported.catalog(prior)?) {
        (_, None) => Ok(()),
        (None, Some((id, catalog))) => Ok(target.set_object(id, catalog)),
        (Some(permission), Some(_)) => Err(pdf_oxide::Error::InvalidOperation(format!("DocMDP certification P {} does not permit the document catalog changes needed by the appearance", permission.p())).into()),
    }
}

fn placed(
    target: &mut lopdf::Document,
    prior: &lopdf::Document,
    document: &Document,
    imported: &Imported,
    Appearance { page, area, artwork, mut attributes }: Appearance<'_>,
) -> Result<ObjectId, PdfError> {
    let sheet = document.page(page)?;
    let page = page_id(sheet)?;
    let to_user = frame(sheet).0.inverse();
    let bounds = placement::area(to_user.transform_rect_bbox(placement::area(area)?))?;
    let normal = artwork_stream(target, imported, artwork, to_user, bounds)?;

    let mut appearance = nested(prior, &attributes, &[AP])?.cloned().unwrap_or_default();
    appearance.set(N, normal);
    attributes.set(TYPE, Object::Name(ANNOT.to_vec()));
    attributes.set(P, page);
    attributes.set(RECT, rectangle(bounds));
    attributes.set(AP, appearance);
    (!attributes.has(SUBTYPE)).then(|| attributes.set(SUBTYPE, Object::Name(AnnotationSubtype::Stamp.pdf_name().as_bytes().to_vec())));
    let annotation = target.try_add_object(attributes)?;
    let sheet = match target.objects.entry(page) {
        Entry::Occupied(held) => held.into_mut(),
        Entry::Vacant(slot) => {
            let mut replacement = prior.get_dictionary(page)?.clone();
            let annotations = entry(prior, &replacement, ANNOTS)?.map(Object::as_array).transpose()?.cloned().unwrap_or_default();
            replacement.set(ANNOTS, annotations);
            slot.insert(replacement.into())
        }
    };
    sheet.as_dict_mut()?.get_mut(ANNOTS)?.as_array_mut()?.push(Object::Reference(annotation));
    Ok(annotation)
}

fn artwork_stream(target: &mut lopdf::Document, imported: &Imported, artwork: Placement<'_>, to_user: Affine, bounds: Rect) -> Result<ObjectId, PdfError> {
    let mut xobjects = Dictionary::new();
    let name = placement::register(&mut xobjects, imported.form(&artwork)?)?;
    let operations = artwork.paint(to_user.then_translate(-bounds.origin().to_vec2()), name)?.collect::<Vec<_>>();
    Ok(target.try_add_object(Stream::new(
        dictionary! {
            TYPE => Object::Name(XOBJECT.to_vec()),
            SUBTYPE => Object::Name(FORM.to_vec()),
            BBOX => rectangle(bounds.size().to_rect()),
            RESOURCES => dictionary! { XOBJECT => xobjects },
        },
        Content { operations }.encode()?,
    ))?)
}

fn rectangle(Rect { x0, y0, x1, y1 }: Rect) -> Vec<Object> { [x0, y0, x1, y1].map(Object::from).into() }

// --- [APPEARANCES] ---------------------------------------------------------------------

#[cfg(feature = "separations")]
pub(crate) fn printed(document: &Document) -> Result<Document, PdfError> {
    let mut pages = document.as_ref().pages().iter().filter(|page| page.raw().contains_key(ANNOTS)).peekable();
    match pages.peek() {
        None => Ok(document.clone()),
        Some(_) => document.revise(|prior, target| {
            pages.try_for_each(|sheet| {
                let page = page_id(sheet)?;
                let mut graphics = Graphics::new(prior, page)?;
                let mut seen = HashSet::new();
                listed(prior, prior.get_dictionary(page)?)?.iter()
                    .filter(|item| item.as_reference().ok().is_none_or(|id| seen.insert(id)))
                    .try_for_each(|item| match resolved(prior, item)? {
                        Object::Dictionary(annotation) => paint(prior, target, &mut graphics, sheet, annotation, Presentation::Print).map(|_| ()),
                        _ => Ok(()),
                    })?;
                let mut projected = graphics.finish(target)?;
                projected.remove(ANNOTS);
                target.set_object(page, projected);
                Ok(())
            })
        }).map(|(document, ())| document),
    }
}

pub(super) fn bake_selected(
    document: &Document,
    picked: &BTreeMap<usize, BTreeSet<ObjectId>>,
    updated: impl FnOnce(&lopdf::Document, &mut lopdf::Document, &[ObjectId]) -> Result<(), PdfError>,
) -> Result<(Document, Vec<ObjectId>), PdfError> {
    match picked.is_empty() {
        true => Ok((document.clone(), Vec::new())),
        false => {
            unsigned(&document.engine()?)?;
            document.revise(|prior, target| {
                let mut baked = Vec::new();
                picked.iter().try_for_each(|(&index, ids)| {
                    paint_selected(prior, target, document.page(index)?, ids, &mut baked)
                })?;
                updated(prior, target, &baked)?;
                Ok(baked)
            })
        }
    }
}

fn paint_selected(
    prior: &lopdf::Document,
    target: &mut lopdf::Document,
    sheet: &Page<'_>,
    ids: &BTreeSet<ObjectId>,
    baked: &mut Vec<ObjectId>,
) -> Result<(), PdfError> {
    let page = page_id(sheet)?;
    let annotations = listed(prior, prior.get_dictionary(page)?)?;
    let mut graphics = Graphics::new(prior, page)?;
    let mut kept = Vec::new();
    let start = baked.len();
    let protected = annotations.iter().filter_map(|annotation| resolved(prior, annotation).ok()?.as_dict().ok()).flat_map(|annotation| {
        [IRT, POPUP].into_iter().chain((annotation.get(SUBTYPE).and_then(Object::as_name).ok() == Some(POPUP)).then_some(PARENT))
            .filter_map(|key| annotation.get(key).and_then(Object::as_reference).ok())
    }).collect::<HashSet<_>>();
    annotations.iter().try_for_each(|annotation| -> Result<(), PdfError> {
        match annotation.as_reference() {
            Ok(id) if ids.contains(&id) && !protected.contains(&id) && paint(prior, target, &mut graphics, sheet, prior.get_dictionary(id)?, Presentation::Display)? => baked.push(id),
            _ => kept.push(annotation.clone()),
        }
        Ok(())
    })?;
    (baked.len() != start).then(|| {
        let mut sheet = graphics.finish(target)?;
        place(&mut sheet, ANNOTS, (!kept.is_empty()).then_some(Object::Array(kept)));
        target.set_object(page, sheet);
        Ok::<_, lopdf::Error>(())
    }).transpose().map(|_| ()).map_err(PdfError::from)
}

fn paint(
    prior: &lopdf::Document,
    target: &mut lopdf::Document,
    graphics: &mut Graphics<'_>,
    sheet: &Page<'_>,
    dictionary: &Dictionary,
    presentation: Presentation,
) -> Result<bool, PdfError> {
    let subtype = entry(prior, dictionary, SUBTYPE)?.and_then(|value| value.as_name().ok()).and_then(|name| str::from_utf8(name).ok());
    let flags = entry(prior, dictionary, F)?.and_then(|value| value.as_i64().ok()).and_then(|flags| u32::try_from(flags).ok()).map_or_else(AnnotationFlags::empty, AnnotationFlags::new);
    let positional = AnnotationFlags::NO_ZOOM | AnnotationFlags::NO_ROTATE | AnnotationFlags::TOGGLE_NO_VIEW;
    let shown = flags.shows(subtype, presentation) && (presentation == Presentation::Print || (!flags.contains(positional) && !dictionary.has(STRUCT_PARENT)));
    let appearance = shown.then(|| normal(prior, dictionary, presentation)).transpose()?.flatten();
    appearance.map(|(id, stream)| -> Result<_, PdfError> {
        let bbox = dimensions(prior, &stream.dict, BBOX)?.map(bounds);
        let rect = dimensions(prior, dictionary, RECT)?.map(bounds);
        let matrix = dimensions(prior, &stream.dict, MATRIX)?.map_or(Affine::IDENTITY, Affine::new);
        Ok(bbox.zip(rect).and_then(|(bbox, rect)| {
            let bbox = matrix.transform_rect_bbox(bbox);
            let [bbox, rect] = [bbox, rect].try_map(placement::area).ok()?;
            let fit = Affine::map_unit_square(rect) * Affine::map_unit_square(bbox).inverse();
            let target = match flags.is_no_rotate() || subtype == Some(AnnotationSubtype::Text.pdf_name()) {
                true => {
                    let anchor = Vec2::new(rect.x0, rect.y1);
                    sheet.initial_transform(false).to_kurbo().inverse().with_translation(anchor).pre_translate(-anchor) * fit
                }
                false => fit,
            };
            target.is_finite().then_some((id, stream, target))
        }))
    }).transpose()?.flatten().map(|(id, stream, matrix)| {
        let form = match id {
            Some(id) if stream.dict.get(SUBTYPE).and_then(Object::as_name).ok() == Some(FORM) => id,
            _ => {
                let mut form = stream.clone();
                form.dict.set(SUBTYPE, Object::Name(FORM.to_vec()));
                target.try_add_object(form)?
            }
        };
        let name = graphics.register(XOBJECT, form)?;
        let layer = dictionary.get(OC).ok().filter(|value| !value.is_null()).map(|value| {
            let group = value.as_reference().or_else(|_| target.try_add_object(value.clone()))?;
            graphics.register(PROPERTIES, group)
        }).transpose()?;
        let tagged = layer.map(|name| Operation::new("BDC", vec![Object::Name(OC.to_vec()), Object::Name(name)]));
        let operations = placement::invoke(name, [Operation::new("cm", matrix.as_coeffs().map(Object::from).into())]);
        let close = tagged.is_some().then(|| Operation::new("EMC", Vec::new()));
        graphics.extend(Stacking::Foreground, tagged.into_iter().chain(operations).chain(close));
        Ok::<_, PdfError>(())
    }).transpose().map(|painted| painted.is_some())
}

fn normal<'pdf>(prior: &'pdf lopdf::Document, dictionary: &'pdf Dictionary, presentation: Presentation) -> Result<Option<(Option<ObjectId>, &'pdf Stream)>, lopdf::Error> {
    let appearances = nested(prior, dictionary, &[AP])?;
    let normal = appearances.and_then(|appearances| appearances.get(N).ok());
    let selected = match normal.map(|value| prior.dereference(value)).transpose()? {
        Some((_, Object::Dictionary(states))) => {
            let state = entry(prior, dictionary, AS)?.map(Object::as_name).transpose()?.or((presentation == Presentation::Display).then_some(b"Off".as_slice()));
            state.and_then(|state| states.get(state).ok()).map(|value| prior.dereference(value)).transpose()?
        }
        other => other,
    };
    Ok(selected.and_then(|(id, value)| value.as_stream().ok().map(|stream| (id, stream))))
}

fn listed<'pdf>(prior: &'pdf lopdf::Document, page: &'pdf Dictionary) -> Result<&'pdf [Object], lopdf::Error> {
    Ok(entry(prior, page, ANNOTS)?.map(Object::as_array).transpose()?.map_or(&[], Vec::as_slice))
}

fn dimensions<const N: usize>(prior: &lopdf::Document, dictionary: &Dictionary, key: &[u8]) -> Result<Option<[f64; N]>, lopdf::Error> {
    let array = entry(prior, dictionary, key)?.map(Object::as_array).transpose()?.and_then(|array| <&[Object; N]>::try_from(array.as_slice()).ok());
    array.map(|values| values.each_ref().try_map(|value| resolved(prior, value)?.as_float_f64())).transpose()
}

fn bounds([x0, y0, x1, y1]: [f64; 4]) -> Rect { Rect::from_points((x0, y0), (x1, y1)) }

pub(super) fn unsigned(engine: &pdf_oxide::PdfDocument) -> Result<(), PdfError> {
    NonZero::new(count_signatures(engine)?).map_or(Ok(()), |count| Err(PdfError::Signed(count)))
}

