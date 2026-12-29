use core::cell::OnceCell;
use core::iter;
use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet, HashSet};

use hayro_interpret::TransformExt as _;
use hayro_syntax::object::dict::keys::{ANNOT, ANNOTS, AP, AS, BBOX, F, FORM, IRT, MATRIX, N, OC, P, PARENT, POPUP, RECT, STRUCT_PARENT, SUBTYPE, TYPE, WIDGET, XOBJECT};
use hayro_syntax::object::{Array, Dict, MaybeRef, ObjectIdentifier};
use hayro_syntax::page::Page;
use kurbo::{Affine, Point, Rect, Vec2};
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::annotation_types::{AnnotationFlags, AnnotationSubtype, Presentation, TextMarkupType};
use pdf_oxide::geometry;
use pdf_oxide::signatures::{DocMdpPermission, certification_permission, count_signatures};
use pdf_oxide::writer::TextMarkupAnnotation;
use rasm_drawing::Visibility;

use crate::document::frame;
use crate::editing::content::{Graphics, Stacking};
use crate::extraction::collected;
use crate::layers::{self, Group};
use crate::objects::{array, decoded, entry, listed, nested, page_id, place, rectangle, resolved};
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

// --- [READING]

pub fn read(document: &Document, pages: impl IntoIterator<Item = usize>) -> Result<Vec<Vec<Annotation>>, PdfError> {
    let engine = document.reader()?;
    collected(document.map_pages(pages, |index, page| {
        let transform = frame(page).0;
        let parsed = engine.get_annotations(index)?;
        let objects = identities(page, parsed.len())?;
        Ok(iter::zip(parsed, objects).map(|(source, object)| Annotation { object, source, transform }).collect())
    }))
}

fn identities(page: &Page<'_>, count: usize) -> Result<Vec<Option<ObjectId>>, lopdf::Error> {
    let mut seen = HashSet::new();
    let mut objects = page
        .raw()
        .get::<Array<'_>>(ANNOTS)
        .into_iter()
        .flat_map(|list| list.raw_iter())
        .filter_map(|item| match item {
            MaybeRef::Ref(id) if seen.insert(id) => Some(u16::try_from(id.gen_number).map(|generation| Some((id.obj_number, generation)))),
            MaybeRef::NotRef(hayro_syntax::object::Object::Dict(_)) => Some(Ok(None)),
            _ => None,
        })
        .collect::<Result<Vec<_>, _>>()?;
    (objects.len() > count).then(|| objects.retain(|id| id.is_none_or(|(number, generation)| page.xref().get::<Dict<'_>>(ObjectIdentifier::new(number, generation.into())).is_some())));
    (objects.len() == count).then_some(objects).ok_or(lopdf::Error::ObjectIdMismatch)
}

pub(super) fn distinct(items: &[Object]) -> impl Iterator<Item = &Object> {
    let mut seen = HashSet::new();
    items.iter().filter(move |item| match item {
        Object::Reference(id) => seen.insert(*id),
        _ => true,
    })
}

// --- [TEXT_MARKUP]

pub fn markup(page: &Page<'_>, kind: TextMarkupType, quads: NEVec<[Point; 4]>) -> Result<TextMarkupAnnotation, PdfError> {
    let transform = frame(page).0.inverse();
    let quads = quads.into_nonempty_iter().map(|quad| quad.map(|point| transform * point)).collect::<NEVec<_>>();
    let origin = quads.first()[0];
    let area = quads.iter().flatten().copied().fold(Rect::from_points(origin, origin), |bounds, point| bounds.union_pt(point));
    quads.iter().flatten().all(|point| point.is_finite()).ok_or(PdfError::Area(area))?;
    Ok(TextMarkupAnnotation::new(
        kind,
        enclosing(area)?,
        quads.into_iter().map(|[first, second, third, fourth]| [first.x, first.y, second.x, second.y, third.x, third.y, fourth.x, fourth.y]).collect(),
    ))
}

pub(super) fn enclosing(area: Rect) -> Result<geometry::Rect, PdfError> {
    let upper = |value: f64| match value.cast::<f32>() {
        rounded if f64::from(rounded) < value => rounded.next_up(),
        rounded => rounded,
    };
    let span = |low: f64, high: f64| {
        let start = -upper(-low);
        let end = upper(high);
        let extent = match end - start {
            length if start + length < end => length.next_up(),
            length => length,
        };
        (start, extent)
    };
    let (x, width) = span(area.x0, area.x1);
    let (y, height) = span(area.y0, area.y1);
    let bounds = geometry::Rect::new(x, y, width, height);
    (area.width() > 0.0 && area.height() > 0.0 && [x, y, bounds.right(), bounds.y_max()].into_iter().all(f32::is_finite)).then_some(bounds).ok_or(PdfError::Area(area))
}

// --- [APPEARANCES]

pub fn append<'source>(document: &Document, additions: impl IntoIterator<Item = Appearance<'source>>) -> Result<(Document, Vec<ObjectId>), PdfError> {
    let additions = additions.into_iter().collect::<Vec<_>>();
    let permission = (!additions.is_empty()).then(|| annotation_permission(document.reader()?)).transpose()?.flatten();
    document.revise(|prior, target| {
        let imported = placement::import_pages(target, Some(document), additions.iter().map(|addition| &addition.artwork))?;
        appearance_catalog(prior, target, &imported, permission)?;
        additions.into_iter().map(|addition| placed(target, prior, document, &imported, addition)).collect()
    })
}

pub fn replace_appearance(document: &Document, page: usize, object: ObjectId, state: Option<&[u8]>, artwork: Placement<'_>) -> Result<Document, PdfError> {
    let engine = document.reader()?;
    let permission = annotation_permission(engine)?;
    document.update(|prior, target| {
        let sheet = document.page(page)?;
        array(prior, prior.get_dictionary(page_id(sheet)?)?, ANNOTS)?.contains(&Object::Reference(object)).ok_or(lopdf::Error::ObjectNotFound(object))?;
        let mut annotation = prior.get_dictionary(object)?.clone();
        let widget = decoded(prior, &annotation, SUBTYPE, Object::as_name)? == Some(WIDGET);
        widget.then(|| unsigned(engine)).transpose()?;
        let bounds = rectangle_of(prior, &annotation, RECT)?.ok_or_else(|| lopdf::Error::DictKey(String::from("Rect")))?;
        let imported = placement::import_pages(target, Some(document), [&artwork])?;
        appearance_catalog(prior, target, &imported, permission)?;
        let replacement = artwork_stream(target, &imported, artwork, frame(sheet).0.inverse(), placement::area(bounds)?)?;
        let mut appearances = nested(prior, &annotation, &[AP])?.cloned().unwrap_or_default();
        let normal = entry(prior, &appearances, N)?;
        let authored = match (normal, state) {
            (Some(Object::Dictionary(states)), state) => {
                let state = state
                    .or(decoded(prior, &annotation, AS, Object::as_name)?)
                    .or_else(|| states.has(b"Off").then_some(b"Off".as_slice()))
                    .ok_or_else(|| pdf_oxide::Error::InvalidOperation("select a normal appearance state for this annotation".to_owned()))?;
                let mut states = states.clone();
                states.set(state, replacement);
                Ok(Object::Dictionary(states))
            }
            (None, Some(state)) => {
                (!annotation.has(AS)).then(|| annotation.set(AS, Object::Name(state.to_vec())));
                Ok(Object::Dictionary(dictionary! { state => replacement }))
            }
            (Some(_), Some(_)) => Err(pdf_oxide::Error::InvalidOperation("this annotation uses one normal appearance stream".to_owned())),
            (_, None) => Ok(Object::Reference(replacement)),
        }?;
        appearances.set(N, authored);
        annotation.set(AP, appearances);
        target.set_object(object, annotation);
        Ok(())
    })
}

fn annotation_permission(engine: &pdf_oxide::PdfDocument) -> Result<Option<DocMdpPermission>, PdfError> {
    let permission = certification_permission(engine)?;
    match permission {
        None | Some(DocMdpPermission::FormFillAndAnnotate) => Ok(permission),
        Some(permission) => Err(pdf_oxide::Error::InvalidOperation(format!("DocMDP certification P {} does not permit annotation editing", permission.p())).into()),
    }
}

pub(super) fn unsigned(engine: &pdf_oxide::PdfDocument) -> Result<(), PdfError> { NonZero::new(count_signatures(engine)?).map_or(Ok(()), |count| Err(PdfError::Signed(count))) }

fn appearance_catalog(prior: &lopdf::Document, target: &mut lopdf::Document, imported: &Imported, permission: Option<DocMdpPermission>) -> Result<(), PdfError> {
    match (permission, imported.catalog(prior)?) {
        (_, None) => Ok(()),
        (None, Some((id, catalog))) => {
            target.set_object(id, catalog);
            Ok(())
        }
        (Some(permission), Some(_)) =>
            Err(pdf_oxide::Error::InvalidOperation(format!("DocMDP certification P {} does not permit the document catalog changes needed by the appearance", permission.p())).into()),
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
    let id = page_id(sheet)?;
    let to_user = frame(sheet).0.inverse();
    let bounds = placement::area(to_user.transform_rect_bbox(placement::area(area)?))?;
    let normal = artwork_stream(target, imported, artwork, to_user, bounds)?;

    let mut appearance = nested(prior, &attributes, &[AP])?.cloned().unwrap_or_default();
    appearance.set(N, normal);
    attributes.set(TYPE, Object::Name(ANNOT.to_vec()));
    attributes.set(P, id);
    attributes.set(RECT, rectangle(bounds));
    attributes.set(AP, appearance);
    (!attributes.has(SUBTYPE)).then(|| attributes.set(SUBTYPE, Object::Name(AnnotationSubtype::Stamp.pdf_name().as_bytes().to_vec())));
    let annotation = target.try_add_object(attributes)?;
    crate::objects::append(prior, target, id, ANNOTS, Object::Reference(annotation))?;
    Ok(annotation)
}

fn artwork_stream(target: &mut lopdf::Document, imported: &Imported, artwork: Placement<'_>, to_user: Affine, bounds: Rect) -> Result<ObjectId, PdfError> {
    let mut xobjects = Dictionary::new();
    let name = placement::register(&mut xobjects, imported.form(&artwork)?)?;
    let operations = artwork.paint(to_user.then_translate(-bounds.origin().to_vec2()), name)?.collect::<Vec<_>>();
    let form = placement::form(bounds.size().to_rect(), dictionary! { XOBJECT => xobjects }, Content { operations }.encode()?)?;
    Ok(target.try_add_object(form)?)
}

// --- [PRINTING]

#[cfg(feature = "separations")]
pub(crate) fn printed(document: &Document) -> Result<Document, PdfError> {
    let mut pages = document.as_ref().pages().iter().filter(|page| page.raw().contains_key(ANNOTS)).peekable();
    match pages.peek() {
        None => Ok(document.clone()),
        Some(_) => document.update(|prior, target| pages.try_for_each(|page| print_page(prior, target, page))),
    }
}

#[cfg(feature = "separations")]
fn print_page(prior: &lopdf::Document, target: &mut lopdf::Document, sheet: &Page<'_>) -> Result<(), PdfError> {
    let page = page_id(sheet)?;
    let mut graphics = Graphics::new(prior, page)?;
    distinct(array(prior, prior.get_dictionary(page)?, ANNOTS)?).try_for_each(|item| match resolved(prior, item)? {
        Object::Dictionary(annotation) => paint(prior, target, &mut graphics, sheet, annotation, None).map(|_| ()),
        _ => Ok(()),
    })?;
    let mut projected = graphics.finish(target)?;
    projected.remove(ANNOTS);
    target.set_object(page, projected);
    Ok(())
}

// --- [FLATTENING]

pub fn flatten(document: &Document, pages: impl IntoIterator<Item = usize>, mut selected: impl FnMut(&Annotation) -> bool) -> Result<(Document, Vec<ObjectId>), PdfError> {
    let pages = pages.into_iter().collect::<BTreeSet<_>>();
    let picked = pages
        .iter()
        .copied()
        .zip(read(document, pages.iter().copied())?)
        .filter_map(|(page, annotations)| {
            let objects = annotations
                .iter()
                .filter(|annotation| annotation.source.subtype_enum != AnnotationSubtype::Widget && selected(annotation))
                .filter_map(|annotation| annotation.object)
                .collect::<BTreeSet<_>>();
            (!objects.is_empty()).then_some((page, objects))
        })
        .collect::<BTreeMap<_, _>>();
    bake_selected(document, &picked, |_, _, _| Ok(()))
}

pub(super) fn bake_selected(
    document: &Document,
    picked: &BTreeMap<usize, BTreeSet<ObjectId>>,
    updated: impl FnOnce(&lopdf::Document, &mut lopdf::Document, &[ObjectId]) -> Result<(), PdfError>,
) -> Result<(Document, Vec<ObjectId>), PdfError> {
    match picked.first_key_value() {
        None => Ok((document.clone(), Vec::new())),
        Some((_, first)) => {
            unsigned(document.reader()?)?;
            document.revise(|prior, target| {
                let mut baked = Vec::new();
                let screen = (OnceCell::new(), picked.len() == 1 && first.len() == 1);
                picked.iter().try_for_each(|(&index, ids)| paint_selected(prior, target, document.page(index)?, ids, &mut baked, &screen))?;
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
    screen: &(OnceCell<ObjectId>, bool),
) -> Result<(), PdfError> {
    let page = page_id(sheet)?;
    let annotations = array(prior, prior.get_dictionary(page)?, ANNOTS)?;
    let mut protected = HashSet::new();
    let mut protect = |link: &Object| {
        protected.extend(prior.dereference(link)?.0);
        Ok::<_, lopdf::Error>(())
    };
    let candidates = distinct(annotations)
        .map(|item| match prior.dereference(item)? {
            (id, Object::Dictionary(annotation)) => {
                let subtype = decoded(prior, annotation, SUBTYPE, Object::as_name)?;
                iter::chain([IRT, POPUP], (subtype == Some(POPUP)).then_some(PARENT)).filter_map(|key| annotation.as_hashmap().get(key)).try_for_each(&mut protect)?;
                let candidate = match (item, id, subtype) {
                    (Object::Reference(raw), Some(resolved), Some(WIDGET)) => Some((*raw, resolved, resolved, annotation)),
                    (Object::Reference(raw), Some(resolved), _) => Some((*raw, resolved, *raw, annotation)),
                    _ => None,
                };
                Ok::<_, lopdf::Error>(candidate.filter(|(_, _, selected, _)| ids.contains(selected)))
            }
            _ => Ok(None),
        })
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    let mut graphics = Graphics::new(prior, page)?;
    let mut painted = HashSet::new();
    candidates.into_iter().filter(|(_, resolved, ..)| !protected.contains(resolved)).try_for_each(|(raw, _, selected, annotation)| {
        paint(prior, target, &mut graphics, sheet, annotation, Some(screen))?.then(|| {
            painted.insert(raw);
            baked.push(selected);
        });
        Ok::<_, PdfError>(())
    })?;
    (!painted.is_empty()).then(|| graphics.finish(target)).transpose()?.into_iter().for_each(|mut updated| {
        let kept = annotations.iter().filter(|item| !matches!(item, Object::Reference(id) if painted.contains(id))).cloned().collect::<Vec<_>>();
        place(&mut updated, ANNOTS, (!kept.is_empty()).then_some(Object::Array(kept)));
        target.set_object(page, updated);
    });
    Ok(())
}

// --- [PAINTING]

fn paint(
    prior: &lopdf::Document,
    target: &mut lopdf::Document,
    graphics: &mut Graphics<'_>,
    sheet: &Page<'_>,
    dictionary: &Dictionary,
    screen: Option<&(OnceCell<ObjectId>, bool)>,
) -> Result<bool, PdfError> {
    let subtype = decoded(prior, dictionary, SUBTYPE, Object::as_name)?.map(str::from_utf8).transpose()?;
    let raw = decoded(prior, dictionary, F, Object::as_i64)?.unwrap_or_default();
    let flags = AnnotationFlags::new(u32::try_from(raw).map_err(lopdf::Error::from)?);
    let position = AnnotationFlags::NO_ZOOM | AnnotationFlags::NO_ROTATE | AnnotationFlags::TOGGLE_NO_VIEW;
    let (presentation, eligible) = match screen {
        Some(_) => (Presentation::Display, !flags.contains(position) && !dictionary.has(STRUCT_PARENT)),
        None => (Presentation::Print, true),
    };
    let shown = eligible && flags.shows(subtype, presentation);
    let appearance = shown.then(|| normal(prior, dictionary, presentation)).transpose()?.flatten();
    let upright = flags.is_no_rotate() || subtype == Some(AnnotationSubtype::Text.pdf_name());
    match appearance {
        Some((id, stream)) if let Some(matrix) = transform(prior, sheet, dictionary, &stream.dict, upright)? => {
            let form = match id {
                Some(id) if decoded(prior, &stream.dict, SUBTYPE, Object::as_name)? == Some(FORM) => id,
                _ => {
                    let mut form = stream.clone();
                    form.dict.set(SUBTYPE, Object::Name(FORM.to_vec()));
                    target.try_add_object(form)?
                }
            };
            let name = graphics.register(XOBJECT, form)?;
            let layer = match dictionary.as_hashmap().get(OC) {
                Some(Object::Reference(group)) => Some(*group),
                Some(Object::Null) | None => None,
                Some(value) => Some(target.try_add_object(value.clone())?),
            };
            let view = match screen {
                Some((group, single)) if !flags.is_printable() => {
                    let label = subtype.filter(|kind| *single && !kind.is_empty()).unwrap_or("Screen annotations");
                    Some(*group.get_or_try_init(|| {
                        let display = Group { name: label.into(), print: Visibility::Hidden, view: Visibility::Visible };
                        Ok::<_, PdfError>(*layers::register(prior, target, [display])?.first())
                    })?)
                }
                _ => None,
            };
            let operations = placement::invoke(name, [Operation::new("cm", matrix.as_coeffs().map(Object::from).into())]);
            graphics.layered(Stacking::Foreground, [view, layer], operations)?;
            Ok(true)
        }
        _ => Ok(false),
    }
}

fn transform(prior: &lopdf::Document, sheet: &Page<'_>, annotation: &Dictionary, form: &Dictionary, upright: bool) -> Result<Option<Affine>, PdfError> {
    let matrix = dimensions(prior, form, MATRIX)?.map_or(Affine::IDENTITY, Affine::new);
    let bbox = rectangle_of(prior, form, BBOX)?.map(|bounds| matrix.transform_rect_bbox(bounds));
    let rect = rectangle_of(prior, annotation, RECT)?;
    match bbox.zip(rect) {
        Some((bounds, area)) if !bounds.is_zero_area() && !area.is_zero_area() => {
            let fit = Affine::map_unit_square(placement::area(area)?) * Affine::map_unit_square(placement::area(bounds)?).inverse();
            let rotation = upright.then(|| {
                let anchor = Vec2::new(area.x0, area.y1);
                sheet.initial_transform(false).to_kurbo().inverse().with_translation(anchor).pre_translate(-anchor)
            });
            let placed = rotation.map_or(fit, |rotation| rotation * fit);
            placed.is_finite().then_some(Some(placed)).ok_or(PdfError::Area(area))
        }
        _ => Ok(None),
    }
}

fn normal<'pdf>(prior: &'pdf lopdf::Document, dictionary: &'pdf Dictionary, presentation: Presentation) -> Result<Option<(Option<ObjectId>, &'pdf Stream)>, lopdf::Error> {
    let appearances = nested(prior, dictionary, &[AP])?;
    let normal = appearances.and_then(|appearances| appearances.as_hashmap().get(N));
    let selected = match normal.map(|value| prior.dereference(value)).transpose()? {
        Some((_, Object::Dictionary(states))) => {
            let state = decoded(prior, dictionary, AS, Object::as_name)?.or((presentation == Presentation::Display).then_some(b"Off".as_slice()));
            state.and_then(|state| states.as_hashmap().get(state)).map(|value| prior.dereference(value)).transpose()?
        }
        other => other,
    };
    match selected {
        None | Some((_, Object::Null)) => Ok(None),
        Some((id, object)) => Ok(Some((id, object.as_stream()?))),
    }
}

// --- [RECTANGLES]

pub(super) fn rectangle_of(prior: &lopdf::Document, dictionary: &Dictionary, key: &[u8]) -> Result<Option<Rect>, lopdf::Error> {
    Ok(dimensions(prior, dictionary, key)?.map(|[x0, y0, x1, y1]| Rect::from_points((x0, y0), (x1, y1))))
}

fn dimensions<const N: usize>(prior: &lopdf::Document, dictionary: &Dictionary, key: &[u8]) -> Result<Option<[f64; N]>, lopdf::Error> {
    listed(prior, dictionary, key)?
        .map(|array| {
            let values = array.as_array::<N>().ok_or_else(|| lopdf::Error::Syntax(format!("expected {N} coordinates, found {}", array.len())))?;
            values.each_ref().try_map(|number| resolved(prior, number)?.as_float_f64())
        })
        .transpose()
}
