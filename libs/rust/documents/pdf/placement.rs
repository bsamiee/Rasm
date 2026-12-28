use core::{iter, ptr};
use std::collections::{BTreeSet, HashMap};

use hayro_syntax::Pdf;
use hayro_syntax::object::dict::keys::{ART_BOX, BBOX, BLEED_BOX, CATALOG, EXTENSIONS, FORM, GROUP, OCPROPERTIES, PAGE, PAGES, RESOURCES, ROOT, SUBTYPE, TRIM_BOX, TYPE, VERSION, XOBJECT};
use hayro_syntax::page::Page;
use indexmap::IndexMap;
use itertools::Itertools as _;
use kurbo::{Affine, Rect};
use lopdf::content::Operation;
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary};

use crate::document::frame;
use crate::layers::selection::Selection;
use crate::objects::graph::import;
use crate::objects::{PDF_2_0, entry, page_id, place, resources, streams, version};
use crate::{Document, PdfError, layers};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Boundary {
    Media,
    Crop,
    Bleed,
    Trim,
    Art,
}

impl Boundary {
    pub fn on(self, document: &Document, index: usize) -> Result<Rect, PdfError> {
        let page = document.page(index)?;
        area(frame(page).0.transform_rect_bbox(self.raw(page)?))
    }

    fn raw(self, page: &Page<'_>) -> Result<Rect, PdfError> {
        let media = page.media_box();
        let crop = page.crop_box();
        let bounds = match self {
            Self::Media => media,
            Self::Crop => crop,
            Self::Bleed => page.raw().get(BLEED_BOX).unwrap_or(crop),
            Self::Trim => page.raw().get(TRIM_BOX).unwrap_or(crop),
            Self::Art => page.raw().get(ART_BOX).unwrap_or(crop),
        }
        .intersect(media);
        area(Rect::new(bounds.x0, bounds.y0, bounds.x1, bounds.y1))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fit {
    ActualSize,
    Contain,
    Cover,
    Stretch,
}

#[derive(Debug, Clone, Copy)]
pub struct Placement<'document> {
    pub source: (&'document Document, usize),
    pub boundary: Boundary = Boundary::Crop,
    pub transform: Affine = Affine::IDENTITY,
    pub clip: Option<Rect> = None,
}

impl Placement<'_> {
    pub fn centered(self, anchor: Boundary, target: Rect, fit: Fit) -> Result<Self, PdfError> {
        let (document, index) = self.source;
        let source = area(self.transform.transform_rect_bbox(anchor.on(document, index)?))?;
        let target = area(target)?;
        let [width, height] = [target.width() / source.width(), target.height() / source.height()];
        let scale = match fit {
            Fit::ActualSize => Affine::IDENTITY,
            Fit::Contain => Affine::scale(width.min(height)),
            Fit::Cover => Affine::scale(width.max(height)),
            Fit::Stretch => Affine::scale_non_uniform(width, height),
        };
        let transform = (scale * self.transform).then_translate(target.center() - scale * source.center());
        transform.is_finite().then_some(Self { transform, ..self }).ok_or(PdfError::Area(target))
    }

    pub(crate) fn paint(self, to_user: Affine, name: Vec<u8>) -> Result<impl Iterator<Item = Operation>, PdfError> {
        let (document, index) = self.source;
        let page = document.page(index)?;
        let raw = self.boundary.raw(page)?;
        let matrix = self.transform * frame(page).0;
        let projected = area(matrix.transform_rect_bbox(raw))?;
        let placed = to_user * matrix;
        (placed.is_finite() && placed.determinant().is_normal()).then_some(()).ok_or(PdfError::Area(projected))?;
        let clip = self.clip.map(window).transpose()?;
        let transform = |affine: Affine| Operation::new("cm", affine.as_coeffs().map(Object::from).into());
        let (screen, content) = clip.map_or((None, placed), |bounds| (Some(iter::once(transform(to_user)).chain(clipping(bounds))), matrix));
        Ok(invoke(name, screen.into_iter().flatten().chain(iter::once(transform(content))).chain(clipping(raw))))
    }
}

pub(crate) struct Imported {
    forms: HashMap<(*const Pdf, usize), ObjectId>,
    pub(crate) properties: Option<Dictionary>,
    pub(crate) version: String,
    pub(crate) extensions: Option<Object>,
}

impl Imported {
    pub(crate) fn form(&self, placement: &Placement<'_>) -> Result<ObjectId, PdfError> {
        let (document, index) = placement.source;
        self.forms.get(&(ptr::from_ref(document.as_ref()), index)).copied().ok_or(PdfError::Page { index, count: document.page_count() })
    }

    pub(crate) fn catalog(&self, prior: &lopdf::Document) -> Result<Option<(ObjectId, Dictionary)>, PdfError> {
        let current = version(prior)?;
        let required = self.version.as_str();
        let existing = prior.catalog()?.as_hashmap().get(EXTENSIONS);
        let updated = self.extensions.as_ref().is_some_and(|extensions| existing != Some(extensions));
        (required > current || updated || self.properties.is_some())
            .then(|| {
                let root = prior.trailer.get(ROOT)?.as_reference()?;
                let mut catalog = prior.get_dictionary(root)?.clone();
                (required > current).then(|| catalog.set(VERSION, Object::Name(required.as_bytes().to_vec())));
                updated.then(|| place(&mut catalog, EXTENSIONS, self.extensions.clone()));
                self.properties.as_ref().into_iter().for_each(|props| catalog.set(OCPROPERTIES, props.clone()));
                Ok((root, catalog))
            })
            .transpose()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GEOMETRY]

pub(crate) fn area(bounds: Rect) -> Result<Rect, PdfError> { (bounds.width() > 0.0 && bounds.height() > 0.0).then(|| window(bounds)).ok_or(PdfError::Area(bounds))? }

fn window(bounds: Rect) -> Result<Rect, PdfError> {
    (bounds.is_finite() && bounds.size().is_finite() && bounds.width() >= 0.0 && bounds.height() >= 0.0).then_some(bounds).ok_or(PdfError::Area(bounds))
}

// --- [CONTENT_STREAMS]

pub(crate) fn invoke(name: Vec<u8>, operations: impl IntoIterator<Item = Operation>) -> impl Iterator<Item = Operation> {
    iter::once(Operation::new("q", Vec::new())).chain(operations).chain([Operation::new("Do", vec![Object::Name(name)]), Operation::new("Q", Vec::new())])
}

fn clipping(bounds: Rect) -> [Operation; 3] {
    [Operation::new("re", [bounds.x0, bounds.y0, bounds.width(), bounds.height()].map(Object::from).into()), Operation::new("W", Vec::new()), Operation::new("n", Vec::new())]
}

// --- [PAGE_IMPORTS]

pub(crate) fn import_pages<'document, 'placement>(
    output: &mut lopdf::Document,
    current: Option<&Document>,
    placements: impl IntoIterator<Item = &'placement Placement<'document>>,
) -> Result<Imported, PdfError>
where
    'document: 'placement,
{
    let mut sources = IndexMap::<_, (_, BTreeSet<_>)>::new();
    placements.into_iter().for_each(|placement| {
        let (document, index) = placement.source;
        sources.entry(ptr::from_ref(document.as_ref())).or_insert_with(|| (document, BTreeSet::new())).1.insert(index);
    });
    let catalogs = iter::chain(current, sources.values().map(|(document, _)| *document))
        .unique_by(|document| ptr::from_ref(document.as_ref()))
        .map(|document| {
            let source = document.structure()?;
            Ok::<_, PdfError>((source, source.catalog()?))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let required = catalogs.iter().try_fold(output.version.as_str(), |required, (source, _)| version(source).map(|version| required.max(version)))?.to_owned();
    let extensions = crate::objects::extensions(catalogs.into_iter())?;
    let mut selections = Vec::new();
    let mut forms = HashMap::new();
    sources.into_iter().try_for_each(|(identity, (document, pages))| {
        let structure = document.structure()?;
        let offset = output.max_id;
        let roots = pages.iter().map(|&index| page_form(structure, document.page(index)?).map(Object::Stream)).collect::<Result<Vec<_>, _>>()?;
        let artwork = |_, object: Option<&Object>| {
            Ok(match object {
                Some(Object::Dictionary(fields)) => !matches!(entry(structure, fields, TYPE)?, Some(Object::Name(name)) if name == PAGE || name == PAGES || name == CATALOG),
                Some(_) => true,
                None => false,
            })
        };
        let imported = match current {
            Some(current) if ptr::eq(document.as_ref(), current.as_ref()) => roots,
            _ => {
                let (imported, moved) = import(output, structure, roots, artwork)?;
                let groups = layers::identifiers(structure)?.filter_map_ok(|id| Some((id, moved.target(id)?))).collect::<Result<IndexMap<_, _>, _>>()?;
                (!groups.is_empty()).then(|| selections.push(Selection { source: structure, groups }));
                imported
            }
        };
        iter::zip(pages, imported).try_for_each(|(index, form)| {
            let id = output.try_add_object(form)?;
            forms.insert((identity, index), id);
            Ok::<_, lopdf::Error>(())
        })?;
        (required.as_str() >= PDF_2_0 && version(structure)? < PDF_2_0).then(|| crate::measurement::promote(output, (offset + 1, 0)..)).transpose()?;
        Ok::<_, PdfError>(())
    })?;
    let properties = match &selections {
        [] => None,
        [_, ..] => {
            let original = current
                .map(|document| {
                    let source = document.structure()?;
                    let groups = layers::identifiers(source)?.map_ok(|id| (id, id)).collect::<Result<_, _>>()?;
                    Ok::<_, PdfError>(Selection { source, groups })
                })
                .transpose()?;
            layers::selection::combine(iter::chain(original, selections), [], None)?
        }
    };
    Ok(Imported { forms, properties, version: required, extensions })
}

fn page_form(structure: &lopdf::Document, page: &Page<'_>) -> Result<Stream, PdfError> {
    let id = page_id(page)?;
    let mut form = form(Boundary::Media.raw(page)?, resources(structure, id)?.cloned().unwrap_or_default(), streams::joined(structure, id)?.unwrap_or_default().into_owned())?;
    place(&mut form.dict, GROUP, entry(structure, structure.get_dictionary(id)?, GROUP)?.cloned());
    Ok(form)
}

// --- [FORM_XOBJECTS]

pub(crate) fn form(Rect { x0, y0, x1, y1 }: Rect, resources: Dictionary, bytes: Vec<u8>) -> Result<Stream, lopdf::Error> {
    let dictionary = dictionary! {
        TYPE => Object::Name(XOBJECT.to_vec()),
        SUBTYPE => Object::Name(FORM.to_vec()),
        BBOX => [x0, y0, x1, y1].map(Object::from).to_vec(),
        RESOURCES => resources,
    };
    let mut stream = Stream::new(dictionary, bytes);
    stream.compress()?;
    Ok(stream)
}

pub(crate) fn register(resources: &mut Dictionary, id: ObjectId) -> Result<Vec<u8>, lopdf::Error> {
    let stem = format!("R{}g{}", id.0, id.1);
    let reference = Object::Reference(id);
    let name = iter::once(stem.clone())
        .chain((1..=resources.len()).map(|ordinal| format!("{stem}_{ordinal}")))
        .find_map(|name| {
            let name = name.into_bytes();
            resources.as_hashmap().get(&name).is_none_or(|object| object == &reference).then_some(name)
        })
        .ok_or(lopdf::Error::ObjectIdMismatch)?;
    resources.set(name.clone(), reference);
    Ok(name)
}
