use core::iter;
use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{ARTIFACT, CONTENTS, OC, PROPERTIES, RESOURCES, XOBJECT};
use indexmap::IndexMap;
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, Stream};
use pdf_oxide::signatures::certification_permission;

use crate::document::frame;
use crate::objects::{page_id, resolved, resources, streams};
use crate::placement::{Placement, import_pages, register};
use crate::{Document, PdfError, layers};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stacking {
    Background,
    Foreground,
}

#[derive(Debug, Clone, Copy)]
pub struct Addition<'document> {
    pub artwork: Placement<'document>,
    pub stacking: Stacking = Stacking::Foreground,
    pub group: Option<ObjectId> = None,
}

pub(crate) struct Graphics<'source> {
    prior: &'source lopdf::Document,
    page: ObjectId,
    resources: Dictionary,
    background: Vec<Operation>,
    foreground: Vec<Operation>,
}

impl<'source> Graphics<'source> {
    pub(crate) fn new(prior: &'source lopdf::Document, page: ObjectId) -> Result<Self, lopdf::Error> {
        Ok(Self { prior, page, resources: resources(prior, page)?.cloned().unwrap_or_default(), background: Vec::new(), foreground: Vec::new() })
    }

    pub(crate) fn register(&mut self, category: &[u8], id: ObjectId) -> Result<Vec<u8>, lopdf::Error> {
        let resources = self.resources.as_hashmap_mut().entry(category.to_vec()).or_insert(Object::Null);
        match resources {
            Object::Dictionary(resources) => register(resources, id),
            value => {
                let mut copy = match resolved(self.prior, value)? {
                    Object::Null => Dictionary::new(),
                    dictionary => dictionary.as_dict()?.clone(),
                };
                let name = register(&mut copy, id)?;
                *value = copy.into();
                Ok(name)
            }
        }
    }

    pub(crate) fn extend(&mut self, stacking: Stacking, operations: impl IntoIterator<Item = Operation>) {
        match stacking {
            Stacking::Background => &mut self.background,
            Stacking::Foreground => &mut self.foreground,
        }
        .extend(operations);
    }

    pub(super) fn layered<const N: usize>(&mut self, stacking: Stacking, groups: [Option<ObjectId>; N], operations: impl IntoIterator<Item = Operation>) -> Result<(), lopdf::Error> {
        let layers = groups.try_map(|group| group.map(|id| self.register(PROPERTIES, id)).transpose())?;
        let begin = layers.into_iter().flatten().map(|name| Operation::new("BDC", vec![Object::Name(OC.to_vec()), Object::Name(name)]));
        let end = groups.into_iter().flatten().map(|_| Operation::new("EMC", Vec::new()));
        self.extend(stacking, begin.chain(operations).chain(end));
        Ok(())
    }

    pub(crate) fn finish(self, updated: &mut lopdf::Document) -> Result<Dictionary, lopdf::Error> {
        let Self { prior, page, resources, mut background, mut foreground } = self;
        let mut sheet = prior.get_dictionary(page)?.clone();
        match (background.is_empty(), foreground.is_empty()) {
            (true, true) => Ok(sheet),
            _ => {
                let original = streams::page(prior, page)?
                    .map(|stream| {
                        let (id, stream) = stream?;
                        id.map_or_else(|| updated.try_add_object(stream.clone()), Ok)
                    })
                    .collect::<Result<Vec<_>, lopdf::Error>>()?;
                (!original.is_empty() && !foreground.is_empty()).then(|| {
                    background.push(Operation::new("q", Vec::new()));
                    drop(foreground.splice(..0, [Operation::new("Q", Vec::new()), Operation::new("n", Vec::new())]));
                });

                let mut write = |operations: Vec<Operation>| {
                    (!operations.is_empty())
                        .then(|| {
                            let mut bytes = Content { operations }.encode()?;
                            bytes.insert(0, b'\n');
                            bytes.push(b'\n');
                            let mut stream = Stream::new(Dictionary::new(), bytes);
                            stream.compress()?;
                            updated.try_add_object(stream)
                        })
                        .transpose()
                };

                let before = write(background)?;
                let after = write(foreground)?;
                let contents = iter::chain(before, original).chain(after).map(Object::Reference).collect::<Vec<_>>();
                sheet.set(CONTENTS, match &contents {
                    deref!([Object::Reference(id)]) => Object::Reference(*id),
                    _ => Object::Array(contents),
                });
                sheet.set(RESOURCES, resources);
                Ok(sheet)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn compose<'source>(document: &Document, additions: impl IntoIterator<Item = (usize, Addition<'source>)>) -> Result<Document, PdfError> {
    let mut selected = IndexMap::<_, Vec<_>>::new();
    additions.into_iter().for_each(|(index, addition)| selected.entry(index).or_default().push(addition));
    match selected.first() {
        None => Ok(document.clone()),
        Some(_) => revision(document, &selected),
    }
}

fn revision(document: &Document, selected: &IndexMap<usize, Vec<Addition<'_>>>) -> Result<Document, PdfError> {
    certification_permission(document.reader()?)?
        .map_or(Ok(()), |permission| Err(pdf_oxide::Error::InvalidOperation(format!("DocMDP certification P {} does not permit page artwork composition", permission.p()))))?;
    document
        .revise(|prior, updated| {
            let mut groups = selected.values().flatten().filter_map(|addition| addition.group).peekable();
            let registered = groups.peek().map(|_| layers::identifiers(prior)).transpose()?.into_iter().flatten().collect::<Result<HashSet<_>, _>>()?;
            groups.try_for_each(|group| registered.contains(&group).ok_or(PdfError::Group(group)))?;

            let artwork = import_pages(updated, Some(document), selected.values().flatten().map(|addition| &addition.artwork))?;
            selected.iter().try_for_each(|(&index, additions)| {
                let page = document.page(index)?;
                let id = page_id(page)?;
                let to_user = frame(page).0.inverse();
                let mut graphics = Graphics::new(prior, id)?;
                additions.iter().try_for_each(|&Addition { artwork: placement, stacking, group }| {
                    let name = graphics.register(XOBJECT, artwork.form(&placement)?)?;
                    let artifact = Operation::new("BMC", vec![Object::Name(ARTIFACT.to_vec())]);
                    let operations = iter::once(artifact).chain(placement.paint(to_user, name)?).chain([Operation::new("EMC", Vec::new())]);
                    graphics.layered(stacking, [group], operations).map_err(PdfError::from)
                })?;

                let sheet = graphics.finish(updated)?;
                updated.set_object(id, sheet);
                Ok::<_, PdfError>(())
            })?;
            artwork.catalog(prior)?.into_iter().for_each(|(root, catalog)| updated.set_object(root, catalog));
            Ok(())
        })
        .map(|(document, ())| document)
}
