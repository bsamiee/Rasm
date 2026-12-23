use core::borrow::Borrow;
use core::iter;
use std::collections::{BTreeMap, HashSet};

use hayro_syntax::object::dict::keys::{
    A, ACRO_FORM, ANNOTS, COUNT, D, DEST, DESTS, DR, FIELDS, KIDS, MARK_INFO, NAME, NAMES, NEED_APPEARANCES, OCG, OPEN_ACTION, PAGES, PARENT, ROOT, S, STRUCT_TREE_ROOT, SUBTYPE, TYPE, XFA,
};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary};
use nonempty_collections::{IntoNonEmptyIterator, NEVec, NonEmptyIterator};
use rasm_drawing::Visibility;
use validated::Validated;

use crate::layers::{self, Group};
use crate::navigation::{self, Navigation};
use crate::objects::{entry, explicit, nested, place, present, references, resolved};
use crate::{Document, PdfError, Subject};

// --- [MODULES] -------------------------------------------------------------------------

mod placement;
mod tagging;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Part {
    pub document: Document,
    pub pages: Option<NEVec<usize>>,
}

struct Source<'document> {
    structure: &'document lopdf::Document,
    navigation: Navigation,
    groups: Vec<(ObjectId, Group)>,

    pages: Vec<ObjectId>,
    sheets: HashSet<ObjectId>,
}

struct Assembly {
    structure: lopdf::Document,
    held: HashSet<ObjectId>,
}

enum Link {
    Kept,
    Rewritten(Option<Vec<Object>>),
    Dropped,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAGE_SELECTION]

pub fn assemble<I>(parts: I, application: &str) -> Result<Document, PdfError>
where I: IntoNonEmptyIterator<Item: Borrow<Part>> {
    let parts = parts.into_nonempty_iter().collect::<NEVec<_>>();
    let (opening, rest) = parts
        .nonempty_iter()
        .enumerate()
        .map(|(index, part)| {
            let Part { document, pages } = part.borrow();
            let subject = Subject::Part(index);
            match source(document) {
                Validated::Good(source) => Validated::from(selection(&source, pages.as_ref()).map(|chosen| (source, chosen)).map_err(|error| (subject, error))),
                Validated::Fail(failures) => Validated::Fail(subject.located()(failures)),
            }
        })
        .next();
    let read = opening.map2(rest.collect::<Validated<Vec<_>, _>>(), |opening, rest| NEVec::from((opening, rest))).ok()?;
    composed(read.nonempty_iter().map(|(source, chosen)| (source, chosen.as_slice())), application)
}

pub fn split<I>(document: &Document, selections: I, application: &str) -> Result<Vec<Document>, PdfError>
where I: IntoIterator<Item = NEVec<usize>> {
    let whole = source(document).ok().map_err(|failures| failures.into_nonempty_iter().next().0)?;
    selections
        .into_iter()
        .enumerate()
        .map(|(index, pages)| {
            selection(&whole, Some(&pages)).and_then(|chosen| composed(nonempty_collections::iter::once((&whole, chosen.as_slice())), application)).map_err(|error| (Subject::Part(index), error))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

fn source(document: &Document) -> Validated<Source<'_>, PdfError> {
    let structure = document.structure().and_then(|structure| layers::entries(structure).map(|groups| (structure, groups)));
    Validated::from(structure).map2(Validated::from(navigation::read(document)), |(structure, groups), navigation| {
        let pages = structure.page_iter().collect::<Vec<_>>();
        let sheets = pages.iter().copied().collect();
        Source { structure, navigation, groups, pages, sheets }
    })
}

fn selection(source: &Source<'_>, pages: Option<&NEVec<usize>>) -> Result<Vec<(usize, ObjectId)>, PdfError> {
    let sheets = &source.pages;
    pages.map_or_else(
        || Ok(sheets.iter().copied().enumerate().collect()),
        |chosen| {
            chosen
                .iter()
                .map(|&index| sheets.get(index).map(|&sheet| (index, sheet)).ok_or((Subject::Page(index), PdfError::Page { index, count: sheets.len() })))
                .collect::<Validated<Vec<_>, _>>()
                .ok()
                .map_err(PdfError::Refused)
        },
    )
}

// --- [MERGING]

fn composed<'source>(parts: impl NonEmptyIterator<Item = (&'source Source<'source>, &'source [(usize, ObjectId)])> + Clone, application: &str) -> Result<Document, PdfError> {
    let opens = |assembly: &Assembly, explicit: &[Object]| matches!(explicit, [Object::Reference(page), ..] if assembly.held.contains(page));
    let link = |assembly: &Assembly, dests: &BTreeMap<Vec<u8>, Vec<Object>>, annotation: &Dictionary| -> Result<Link, lopdf::Error> {
        let structure = &assembly.structure;
        let action = nested(structure, annotation, &[A])?;
        let destination = match (entry(structure, annotation, DEST)?, action) {
            (Some(destination), _) => Some(destination),
            (None, Some(action)) if matches!(entry(structure, action, S)?, Some(Object::Name(b"GoTo"))) => entry(structure, action, D)?,
            (None, Some(_) | None) => None,
        };
        let dead = match entry(structure, annotation, SUBTYPE)? {
            Some(Object::Name(b"Link")) => Link::Dropped,
            Some(_) | None => Link::Rewritten(None),
        };
        Ok(match destination {
            None => Link::Kept,
            Some(Object::Array(explicit)) if opens(assembly, explicit) => Link::Kept,
            Some(Object::Name(name) | Object::String(name, _)) => dests.get(name).filter(|explicit| opens(assembly, explicit)).map_or(dead, |explicit| Link::Rewritten(Some(explicit.clone()))),
            Some(_) => dead,
        })
    };
    let edited = |assembly: &mut Assembly, dests: &BTreeMap<Vec<u8>, Vec<Object>>, mut element: Object| -> Result<Option<Object>, lopdf::Error> {
        let verdict = match resolved(&assembly.structure, &element)? {
            Object::Dictionary(annotation) => link(assembly, dests, annotation)?,
            _ => Link::Dropped,
        };
        match verdict {
            Link::Kept => Ok(Some(element)),
            Link::Rewritten(destination) => {
                let annotation = match element {
                    Object::Reference(id) => assembly.structure.get_dictionary_mut(id)?,
                    _ => element.as_dict_mut()?,
                };
                drop(annotation.remove(A));
                place(annotation, DEST, destination.map(Object::Array));
                Ok(Some(element))
            }
            Link::Dropped => Ok(None),
        }
    };
    let linked = |assembly: &mut Assembly, page: ObjectId, dests: &BTreeMap<Vec<u8>, Vec<Object>>| -> Result<(), lopdf::Error> {
        match entry(&assembly.structure, assembly.structure.get_dictionary(page)?, ANNOTS)?.map(Object::as_array).transpose()?.cloned() {
            None => Ok(()),
            Some(listed) => {
                let retained = listed.into_iter().map(|element| edited(assembly, dests, element)).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
                assembly.structure.get_dictionary_mut(page).map(|sheet| sheet.set(ANNOTS, retained))
            }
        }
    };

    let mut merged = lopdf::Document::with_version(parts.clone().map(|(source, _)| source.structure.version.as_str()).max());
    let placed = parts.clone().map(|(source, chosen)| placement::append(source, &mut merged, chosen)).collect::<Result<NEVec<_>, _>>()?;
    let roots = placed.nonempty_iter().map(|placement| placement.trailer.get(ROOT).and_then(Object::as_reference)).collect::<Result<NEVec<_>, _>>()?;
    let catalogs = roots.nonempty_iter().map(|&root| merged.get_dictionary(root).cloned()).collect::<Result<NEVec<_>, _>>()?;
    let pages = placed.iter().flat_map(|placement| placement.pages.iter().copied()).collect::<Vec<_>>();
    let mut assembly = Assembly { structure: merged, held: placed.iter().flat_map(|placement| placement.originals.iter().copied()).collect() };
    let page_tree = assembly.structure.try_new_object_id()?;
    pages.iter().try_for_each(|&page| assembly.structure.get_dictionary_mut(page).map(|sheet| sheet.set(PARENT, page_tree)))?;
    let kids = pages.iter().copied().map(Object::Reference).collect::<Vec<_>>();
    let count = i64::try_from(kids.len()).map_err(lopdf::Error::from)?;
    assembly.structure.set_object(page_tree, dictionary! { TYPE => Object::Name(PAGES.to_vec()), KIDS => kids, COUNT => count });

    let mut others = BTreeMap::<_, BTreeMap<_, _>>::new();
    let retain = |target: &mut BTreeMap<_, _>, leaves: Vec<(_, &Object)>| {
        leaves.into_iter().rev().for_each(|(key, value)| {
            target.entry(key).or_insert_with(|| value.clone());
        });
    };
    let destinations = catalogs
        .iter()
        .map(|catalog| {
            let structure = &assembly.structure;
            let mut dests = nested(structure, catalog, &[DESTS])?.into_iter().flat_map(Dictionary::iter).map(|(key, value)| (key.clone(), value)).collect::<BTreeMap<_, _>>();
            nested(structure, catalog, &[NAMES])?.into_iter().flat_map(Dictionary::iter).try_for_each(|(kind, root)| {
                let branch = resolved(structure, root)?.as_dict()?;
                let leaves = crate::objects::leaves(structure, branch, NAMES, &|key, value| Ok((key.as_str()?.to_vec(), value)))?;
                match kind {
                    kind if kind == DESTS => dests.extend(leaves),
                    _ => retain(others.entry(kind.clone()).or_default(), leaves),
                }
                Ok::<_, lopdf::Error>(())
            })?;
            dests
                .into_iter()
                .map(|(name, value)| Ok::<_, lopdf::Error>(explicit(structure, value)?.map(|target| (name, target.to_vec()))))
                .filter_map(Result::transpose)
                .collect::<Result<BTreeMap<_, _>, _>>()
        })
        .collect::<Result<Vec<_>, _>>()?;
    iter::zip(&placed, &destinations).try_for_each(|(placement, dests)| placement.originals.iter().try_for_each(|&page| linked(&mut assembly, page, dests)))?;

    let widgets = assembly.held.iter().map(|&page| annotations(&assembly, page)).flatten_ok().collect::<Result<HashSet<_>, _>>()?;
    let mut interactive = None;
    let mut roots_of_fields = Vec::new();
    let mut resources = BTreeMap::<_, Dictionary>::new();
    let resource = |target: &mut Dictionary, reference: &Object| {
        resolved(&assembly.structure, reference)?.as_dict()?.iter().for_each(|(key, value)| {
            target.as_hashmap_mut().entry(key.clone()).or_insert_with(|| value.clone());
        });
        Ok::<_, lopdf::Error>(())
    };
    let appearances = catalogs.iter().filter_map(|catalog| nested(&assembly.structure, catalog, &[ACRO_FORM]).transpose()).try_fold(false, |appearances, form| {
        let form = form?;
        interactive.get_or_insert(form);
        entry(&assembly.structure, form, FIELDS)?.map(Object::as_array).transpose()?.into_iter().flatten().try_for_each(|field| field.as_reference().map(|id| roots_of_fields.push(id)))?;
        nested(&assembly.structure, form, &[DR])?.into_iter().flat_map(Dictionary::iter).try_for_each(|(category, reference)| resource(resources.entry(category.clone()).or_default(), reference))?;
        entry(&assembly.structure, form, NEED_APPEARANCES).map(|needed| appearances || matches!(needed, Some(Object::Boolean(true))))
    })?;
    let interactive = interactive.cloned();
    let mut retention = BTreeMap::new();
    let fields = roots_of_fields
        .into_iter()
        .map(|field| retained(&mut assembly, field, &widgets, &mut retention).map(|keep| keep.then_some(Object::Reference(field))))
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    let interactive = interactive.zip(NEVec::try_from_vec(fields)).map(|(mut form, fields)| {
        drop(form.remove(XFA));
        form.set(FIELDS, Object::Array(fields.into()));
        form.as_hashmap_mut().extend(present([
            (DR, (!resources.is_empty()).then(|| Object::Dictionary(resources.into_iter().map(|(category, entries)| (category, Object::Dictionary(entries))).collect()))),
            (NEED_APPEARANCES, appearances.then_some(Object::Boolean(true))),
        ]));
        form
    });

    let structure_root = assembly.structure.try_new_object_id()?;
    let tree = tagging::merge(&mut assembly, catalogs.as_ref(), placed.as_ref(), structure_root)?;

    let dests = destinations.into_iter().rev().flatten().filter(|(_, target)| opens(&assembly, target)).map(|(name, target)| (name, Object::Array(target))).collect::<BTreeMap<_, _>>();
    let names = iter::once((DESTS.to_vec(), dests))
        .chain(others)
        .filter(|(_, entries)| !entries.is_empty())
        .map(|(kind, entries)| (kind, Object::Dictionary(dictionary! { NAMES => entries.into_iter().flat_map(|(name, value)| [Object::string_literal(name), value]).collect::<Vec<_>>() })))
        .collect::<Dictionary>();
    let opening = match entry(&assembly.structure, catalogs.first(), OPEN_ACTION)? {
        None => true,
        Some(Object::Array(target)) => opens(&assembly, target),
        Some(Object::Dictionary(action)) => match entry(&assembly.structure, action, D)? {
            Some(Object::Array(target)) => opens(&assembly, target),
            Some(_) | None => true,
        },
        Some(_) => false,
    };
    let catalog = catalogs
        .into_nonempty_iter()
        .next()
        .0
        .into_iter()
        .filter(|(key, _)| ![DESTS, NAMES, ACRO_FORM, STRUCT_TREE_ROOT].contains(&key.as_slice()) && (opening || key.as_slice() != OPEN_ACTION))
        .chain(present([
            (PAGES, Some(Object::Reference(page_tree))),
            (NAMES, (!names.is_empty()).then_some(Object::Dictionary(names))),
            (ACRO_FORM, interactive.map(Object::Dictionary)),
            (STRUCT_TREE_ROOT, tree.as_ref().map(|_| Object::Reference(structure_root))),
            (MARK_INFO, tree.as_ref().map(|_| Object::Dictionary(dictionary! { "Marked" => true }))),
        ]))
        .collect::<Dictionary>();
    assembly.structure.objects.extend(iter::once((*roots.first(), Object::Dictionary(catalog))).chain(tree.map(|tree| (structure_root, Object::Dictionary(tree)))));
    assembly.structure.trailer = placed.first().trailer.clone();
    assembly.structure.prune_objects();

    let mut bindings = assembly
        .structure
        .objects
        .iter()
        .filter_map(|(&id, object)| match object {
            Object::Dictionary(node) if node.has_type(OCG) => Some((id, node)),
            _ => None,
        })
        .collect::<BTreeMap<_, _>>();
    let mut registered = placed.iter().flat_map(|placement| &placement.groups).filter_map(|(id, group)| bindings.remove(id).map(|_| (*id, group.clone()))).collect::<Vec<_>>();
    bindings.into_iter().try_for_each(|(id, node)| {
        node.get_deref(NAME, &assembly.structure).and_then(decode_text_string).map(|name| registered.push((id, Group { name: name.into(), print: Visibility::Visible, view: Visibility::Visible })))
    })?;

    navigation::write(&mut assembly.structure, &pages, &navigation::assembled(parts.into_iter().map(|(source, chosen)| (&source.navigation, chosen.iter().map(|&(index, _)| index)))))?;
    NEVec::try_from_vec(registered).map(|registered| layers::apply(&mut assembly.structure, registered.as_ref(), application)).transpose()?;
    Document::from_structure(assembly.structure)
}

fn annotations(assembly: &Assembly, page: ObjectId) -> Result<impl Iterator<Item = ObjectId>, lopdf::Error> {
    Ok(entry(&assembly.structure, assembly.structure.get_dictionary(page)?, ANNOTS)?.map(Object::as_array).transpose()?.into_iter().flat_map(|items| references(items)))
}

#[stacksafe::stacksafe]
fn retained(assembly: &mut Assembly, root: ObjectId, widgets: &HashSet<ObjectId>, retention: &mut BTreeMap<ObjectId, Option<bool>>) -> Result<bool, lopdf::Error> {
    match retention.get(&root).copied() {
        Some(keep) => keep.ok_or(lopdf::Error::ReferenceCycle(root)),
        None => {
            retention.insert(root, None);
            let children = entry(&assembly.structure, assembly.structure.get_dictionary(root)?, KIDS)?.map(Object::as_array).transpose()?.cloned();
            let kept = children
                .map(|kids| {
                    kids.into_iter().map(|kid| retained(assembly, kid.as_reference()?, widgets, retention).map(|keep| keep.then_some(kid))).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()
                })
                .transpose()?;
            let keep = widgets.contains(&root) || kept.as_ref().is_some_and(|kids| !kids.is_empty());
            kept.map(|kids| assembly.structure.get_dictionary_mut(root).map(|node| node.set(KIDS, kids))).transpose()?;
            retention.insert(root, Some(keep));
            Ok(keep)
        }
    }
}
