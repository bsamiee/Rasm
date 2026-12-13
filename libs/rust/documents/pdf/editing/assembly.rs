use core::borrow::Borrow;
use core::iter;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{
    A, ACRO_FORM, ANNOTS, CLASS_MAP, COUNT, CROP_BOX, D, DEST, DESTS, DR, ENCRYPT, FIELDS, K, KIDS, MARK_INFO, MEDIA_BOX, NAME, NAMES, NEED_APPEARANCES, NUMS, OBJR, OCG, OCPROPERTIES, OPEN_ACTION,
    OUTLINES, P, PAGE_LABELS, PAGES, PARENT, PARENT_TREE, PARENT_TREE_NEXT_KEY, PG, PREV, RESOURCES, ROLE_MAP, ROOT, ROTATE, S, STRUCT_PARENT, STRUCT_PARENTS, STRUCT_TREE_ROOT, SUBTYPE, TYPE, XFA,
    XREF_STM,
};
use itertools::Either;
use lopdf::{Dictionary, Object, ObjectId, Stream, decode_text_string, dictionary};
use nonempty_collections::{IntoNonEmptyIterator, NEVec, NonEmptyIterator as _};
use rasm_drawing::Visibility;
use validated::Validated;

use crate::layers::{self, Group};
use crate::navigation::{self, Navigation};
use crate::{Document, PdfError, Subject, entry, nested, resolved};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Part {
    pub document: Document,
    pub pages: Option<NEVec<usize>>,
}

struct Source {
    structure: lopdf::Document,
    navigation: Navigation,
    groups: Vec<(ObjectId, Group)>,
}

struct Placement {
    trailer: Dictionary,
    pages: Vec<ObjectId>,
    groups: Vec<(ObjectId, Group)>,
}

struct Assembly {
    structure: lopdf::Document,
    held: HashSet<ObjectId>,
}

struct Tagging {
    kids: Vec<Object>,
    numbers: Vec<(i64, Object)>,
    span: i64,
    tree: Dictionary,
}

enum Link {
    Kept,
    Rewritten(Option<Vec<Object>>),
    Dropped,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn assemble<I>(parts: I, application: &str) -> Result<Document, PdfError>
where I: IntoNonEmptyIterator<Item: Borrow<Part>> {
    let (opening, rest) = parts
        .into_nonempty_iter()
        .enumerate()
        .map(|(index, part)| {
            let Part { document, pages } = part.borrow();
            let located = |error: PdfError| (Subject::Part(index), error);
            source(document).ok().map_or_else(
                |failures| Validated::Fail(failures.into_nonempty_iter().map(located).collect()),
                |source| Validated::from(selection(&source, pages.as_ref()).map(|chosen| (source, chosen)).map_err(located)),
            )
        })
        .next();
    let read = opening.map2(rest.collect::<Validated<Vec<_>, _>>(), |opening, rest| NEVec::from((opening, rest))).ok().map_err(PdfError::Refused)?;
    composed(&read.nonempty_iter().map(|(source, chosen)| (source, chosen.as_slice())).collect::<NEVec<_>>(), application)
}

pub fn split<I>(document: &Document, selections: I, application: &str) -> Result<Vec<Document>, PdfError>
where I: IntoIterator<Item = NEVec<usize>> {
    let whole = source(document).ok().map_err(|failures| failures.into_nonempty_iter().next().0)?;
    selections
        .into_iter()
        .enumerate()
        .map(|(index, pages)| selection(&whole, Some(&pages)).and_then(|chosen| composed(&NEVec::new((&whole, chosen.as_slice())), application)).map_err(|error| (Subject::Part(index), error)))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

fn source(document: &Document) -> Validated<Source, PdfError> {
    let structure = crate::structure(document).and_then(|structure| layers::entries(&structure).map(|groups| (structure, groups)));
    Validated::from(structure).map2(Validated::from(navigation::read(document)), |(structure, groups), navigation| Source { structure, navigation, groups })
}

fn selection(source: &Source, pages: Option<&NEVec<usize>>) -> Result<Vec<(usize, ObjectId)>, PdfError> {
    let sheets = source.structure.page_iter().collect::<Vec<_>>();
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

fn composed(parts: &NEVec<(&Source, &[(usize, ObjectId)])>, application: &str) -> Result<Document, PdfError> {
    let opens = |assembly: &Assembly, explicit: &[Object]| matches!(explicit, [Object::Reference(page), ..] if assembly.held.contains(page));
    let planned = |(key, value): (&'static [u8], Option<Object>)| value.map(|value| (key.to_vec(), value));
    let linked = |assembly: &mut Assembly, page: ObjectId, dests: &BTreeMap<Vec<u8>, Vec<Object>>| -> Result<(), lopdf::Error> {
        let link = |annotation: &Dictionary| -> Result<Link, lopdf::Error> {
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
        let edited = |target: &mut lopdf::Document, element: Object, destination: Option<Vec<Object>>| {
            let edit = |annotation: &mut Dictionary| {
                annotation.as_hashmap_mut().retain(|key, _| ![A, DEST].contains(&key.as_slice()));
                annotation.as_hashmap_mut().extend(destination.map(|explicit| (DEST.to_vec(), Object::Array(explicit))));
            };
            match element {
                Object::Reference(id) => target.get_dictionary_mut(id).map(edit).map(|()| Object::Reference(id)),
                Object::Dictionary(mut annotation) => {
                    edit(&mut annotation);
                    Ok(Object::Dictionary(annotation))
                }
                other @ (Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(_, _) | Object::Array(_) | Object::Stream(_)) => Ok(other),
            }
        };
        let verdicts = entry(&assembly.structure, assembly.structure.get_dictionary(page)?, ANNOTS)?
            .map(Object::as_array)
            .transpose()?
            .map(|listed| {
                listed
                    .iter()
                    .map(|element| {
                        let verdict = match resolved(&assembly.structure, element)? {
                            Object::Dictionary(annotation) => link(annotation)?,
                            Object::Null
                            | Object::Boolean(_)
                            | Object::Integer(_)
                            | Object::Real(_)
                            | Object::Name(_)
                            | Object::String(_, _)
                            | Object::Array(_)
                            | Object::Stream(_)
                            | Object::Reference(_) => Link::Dropped,
                        };
                        Ok::<_, lopdf::Error>((element.clone(), verdict))
                    })
                    .try_collect::<Vec<_>>()
            })
            .transpose()?;
        verdicts.map_or(Ok(()), |verdicts| {
            let retained = verdicts
                .into_iter()
                .filter_map(|(element, verdict)| match verdict {
                    Link::Kept => Some(Ok(element)),
                    Link::Rewritten(destination) => Some(edited(&mut assembly.structure, element, destination)),
                    Link::Dropped => None,
                })
                .try_collect::<Vec<_>>()?;
            assembly.structure.get_dictionary_mut(page).map(|sheet| sheet.set(ANNOTS, retained))
        })
    };
    let mut merged = lopdf::Document::with_version(parts.nonempty_iter().map(|(source, _)| source.structure.version.as_str()).max());
    let placed = parts.nonempty_iter().map(|&(source, chosen)| placed(source, &mut merged, chosen)).collect::<Result<NEVec<_>, _>>()?;
    let roots = placed.nonempty_iter().map(|placement| placement.trailer.get(ROOT).and_then(Object::as_reference)).collect::<Result<NEVec<_>, _>>()?;
    let catalogs = roots.nonempty_iter().map(|&root| merged.get_dictionary(root).cloned()).collect::<Result<NEVec<_>, _>>()?;
    let kept = placed
        .iter()
        .map(|placement| {
            placement
                .pages
                .iter()
                .scan(HashSet::new(), |seen, &page| {
                    let copied = || {
                        merged.try_add_object(
                            merged
                                .get_dictionary(page)?
                                .iter()
                                .filter(|(key, _)| ![ANNOTS, STRUCT_PARENTS].contains(&key.as_slice()))
                                .map(|(key, value)| (key.clone(), value.clone()))
                                .collect::<Dictionary>(),
                        )
                    };
                    Some(seen.insert(page).then_some(page).map_or_else(copied, Ok).map(|copy| (page, copy)))
                })
                .try_collect::<Vec<_>>()
        })
        .try_collect::<Vec<_>>()?;
    let pages = kept.iter().flatten().map(|&(_, page)| page).collect::<Vec<_>>();
    let mut assembly = Assembly { structure: merged, held: pages.iter().copied().collect() };
    let page_tree = assembly.structure.try_new_object_id()?;
    pages.iter().try_for_each(|&page| assembly.structure.get_dictionary_mut(page).map(|sheet| sheet.set(PARENT, page_tree)))?;
    assembly.structure.set_object(
        page_tree,
        dictionary! { TYPE => Object::Name(PAGES.to_vec()), KIDS => pages.iter().copied().map(Object::Reference).collect::<Vec<_>>(), COUNT => pages.len().saturating_cast::<i64>() },
    );
    let directory = |catalog: &Dictionary| -> Result<BTreeMap<Vec<u8>, BTreeMap<Vec<u8>, Object>>, lopdf::Error> {
        let structure = &assembly.structure;
        let name = |key: &Object| key.as_str().map(<[u8]>::to_vec);
        let legacy = nested(structure, catalog, &[DESTS])?.into_iter().flat_map(Dictionary::iter).map(|(key, value)| (key.clone(), value.clone())).collect::<Vec<_>>();
        let trees = nested(structure, catalog, &[NAMES])?
            .into_iter()
            .flat_map(Dictionary::iter)
            .map(|(kind, root)| resolved(structure, root).and_then(Object::as_dict).and_then(|root| crate::leaves(structure, root, NAMES, &name)).map(|found| (kind.clone(), found)))
            .try_collect::<Vec<_>>()?;
        Ok(itertools::Itertools::into_group_map(iter::once((DESTS.to_vec(), legacy)).chain(trees))
            .into_iter()
            .map(|(kind, lists)| (kind, lists.into_iter().flatten().collect::<BTreeMap<_, _>>()))
            .collect())
    };
    let trees = catalogs.iter().map(directory).try_collect::<Vec<_>>()?;
    let explicit = |value: &Object| -> Result<Option<Vec<Object>>, lopdf::Error> {
        Ok(match resolved(&assembly.structure, value)? {
            Object::Array(explicit) => Some(explicit.clone()),
            Object::Dictionary(action) => entry(&assembly.structure, action, D)?.map(Object::as_array).transpose()?.cloned(),
            Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(_, _) | Object::Stream(_) | Object::Reference(_) => None,
        })
    };
    let destinations = trees
        .iter()
        .map(|named| {
            named
                .get(DESTS)
                .into_iter()
                .flatten()
                .map(|(name, value)| explicit(value).map(|target| target.map(|target| (name.clone(), target))))
                .filter_map(Result::transpose)
                .try_collect::<BTreeMap<_, _>>()
        })
        .try_collect::<Vec<_>>()?;
    iter::zip(&kept, &destinations).try_for_each(|(sheets, dests)| sheets.iter().filter(|(original, page)| original == page).try_for_each(|&(_, page)| linked(&mut assembly, page, dests)))?;
    let widgets = pages.iter().map(|&page| annotations(&assembly, page)).try_collect::<Vec<_>>()?.into_iter().flatten().collect::<HashSet<_>>();
    let forms = catalogs.iter().map(|catalog| nested(&assembly.structure, catalog, &[ACRO_FORM]).map(Option::<&Dictionary>::cloned)).try_collect::<Vec<_>>()?;
    let fields = forms
        .iter()
        .flatten()
        .map(|form| entry(&assembly.structure, form, FIELDS)?.map(Object::as_array).transpose()?.into_iter().flatten().map(Object::as_reference).try_collect::<Vec<_>>())
        .try_collect::<Vec<_>>()?
        .into_iter()
        .flatten()
        .map(|field| retained(&mut assembly, field, &widgets, &imbl::HashSet::new()).map(|keep| keep.then_some(Object::Reference(field))))
        .filter_map(Result::transpose)
        .try_collect::<Vec<_>>()?;
    let resources = itertools::Itertools::into_group_map(
        forms
            .iter()
            .flatten()
            .map(|form| {
                nested(&assembly.structure, form, &[DR])?
                    .into_iter()
                    .flat_map(Dictionary::iter)
                    .map(|(category, value)| resolved(&assembly.structure, value).and_then(Object::as_dict).map(|entries| (category.clone(), entries.clone())))
                    .try_collect::<Vec<_>>()
            })
            .try_collect::<Vec<_>>()?
            .into_iter()
            .flatten(),
    )
    .into_iter()
    .map(|(category, entries)| (category, entries.into_iter().rev().flatten().collect::<Dictionary>()))
    .collect::<BTreeMap<_, _>>();
    let appearances = forms.iter().flatten().try_fold(false, |any, form| entry(&assembly.structure, form, NEED_APPEARANCES).map(|needed| any || matches!(needed, Some(Object::Boolean(true)))))?;
    let interactive = forms.into_iter().flatten().next().zip(NEVec::try_from_vec(fields)).map(|(form, fields)| {
        let resources = (!resources.is_empty()).then(|| Object::Dictionary(resources.into_iter().map(|(category, entries)| (category, Object::Dictionary(entries))).collect()));
        form.into_iter()
            .filter(|(key, _)| key.as_slice() != XFA)
            .chain([(FIELDS, Some(Object::Array(fields.into()))), (DR, resources), (NEED_APPEARANCES, appearances.then_some(Object::Boolean(true)))].into_iter().filter_map(planned))
            .collect::<Dictionary>()
    });
    let structure_root = assembly.structure.try_new_object_id()?;
    let steps = iter::zip(&catalogs, &kept)
        .scan(0_i64, |base, (catalog, sheets)| {
            Some(tagging(&mut assembly, catalog, sheets, *base, structure_root).and_then(|found| {
                *base = found.as_ref().map_or(Ok(*base), |tagging| i64::try_from(i128::from(*base) + i128::from(tagging.span)))?;
                Ok((found, *base))
            }))
        })
        .try_collect::<Vec<_>>()?;
    let next_key = steps.last().map_or(0, |&(_, next)| next);
    let tagged = steps.into_iter().filter_map(|(found, _)| found).collect::<Vec<_>>();
    let dests = destinations.iter().flatten().filter(|(_, target)| opens(&assembly, target)).rev().map(|(name, target)| (name.clone(), Object::Array(target.clone()))).collect::<BTreeMap<_, _>>();
    let others = itertools::Itertools::into_group_map(trees.into_iter().flat_map(|named| named.into_iter().filter(|(kind, _)| kind.as_slice() != DESTS)))
        .into_iter()
        .map(|(kind, entries)| (kind, entries.into_iter().rev().flatten().collect::<BTreeMap<_, _>>()))
        .collect::<BTreeMap<_, _>>();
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
    let tree = NEVec::try_from_vec(tagged)
        .map(|tagged| {
            let unioned = |key: &[u8]| {
                let found = tagged.iter().map(|tagging| nested(&assembly.structure, &tagging.tree, &[key])).try_collect::<Vec<_>>()?;
                Ok::<_, lopdf::Error>(found.into_iter().flatten().flat_map(Dictionary::iter).rev().map(|(name, value)| (name.clone(), value.clone())).collect::<Dictionary>())
            };
            let numbers =
                tagged.iter().flat_map(|tagging| tagging.numbers.iter().cloned()).collect::<BTreeMap<_, _>>().into_iter().flat_map(|(key, value)| [Object::Integer(key), value]).collect::<Vec<_>>();
            Ok::<_, lopdf::Error>(dictionary! {
                TYPE => Object::Name(STRUCT_TREE_ROOT.to_vec()),
                K => tagged.iter().flat_map(|tagging| tagging.kids.iter().cloned()).collect::<Vec<_>>(),
                PARENT_TREE => dictionary! { NUMS => numbers },
                PARENT_TREE_NEXT_KEY => next_key,
                ROLE_MAP => unioned(ROLE_MAP)?,
                CLASS_MAP => unioned(CLASS_MAP)?,
            })
        })
        .transpose()?;
    let catalog = catalogs
        .into_nonempty_iter()
        .next()
        .0
        .into_iter()
        .filter(|(key, _)| ![OUTLINES, PAGE_LABELS, DESTS, NAMES, ACRO_FORM, STRUCT_TREE_ROOT, OCPROPERTIES].contains(&key.as_slice()) && (opening || key.as_slice() != OPEN_ACTION))
        .chain(
            [
                (PAGES, Some(Object::Reference(page_tree))),
                (NAMES, (!names.is_empty()).then_some(Object::Dictionary(names))),
                (ACRO_FORM, interactive.map(Object::Dictionary)),
                (STRUCT_TREE_ROOT, tree.as_ref().map(|_| Object::Reference(structure_root))),
                (MARK_INFO, tree.as_ref().map(|_| Object::Dictionary(dictionary! { "Marked" => true }))),
            ]
            .into_iter()
            .filter_map(planned),
        )
        .collect::<Dictionary>();
    assembly.structure.objects.extend(iter::once((*roots.first(), Object::Dictionary(catalog))).chain(tree.map(|tree| (structure_root, Object::Dictionary(tree)))));
    assembly.structure.trailer = placed.first().trailer.iter().filter(|(key, _)| ![PREV, XREF_STM, ENCRYPT].contains(&key.as_slice())).map(|(key, value)| (key.clone(), value.clone())).collect();
    assembly.structure.prune_objects();
    let bindings = placed.iter().flat_map(|placement| &placement.groups).map(|(id, group)| (*id, group)).collect::<HashMap<_, _>>();
    let registered = assembly
        .structure
        .objects
        .iter()
        .filter_map(|(&id, object)| match object {
            Object::Dictionary(node) => node.has_type(OCG).then_some((id, node)),
            Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(_, _) | Object::Array(_) | Object::Stream(_) | Object::Reference(_) => None,
        })
        .map(|(id, node)| {
            bindings.get(&id).map_or_else(
                || node.get_deref(NAME, &assembly.structure).and_then(decode_text_string).map(|name| (id, Group { name: name.into(), print: Visibility::Visible, view: Visibility::Visible })),
                |&group| Ok((id, group.clone())),
            )
        })
        .try_collect::<Vec<_>>()?;
    let indices = parts.iter().map(|(_, chosen)| chosen.iter().map(|&(index, _)| index).collect::<Vec<_>>()).collect::<Vec<_>>();
    navigation::write(&mut assembly.structure, &navigation::assembled(iter::zip(parts, &indices).map(|((source, _), sheets)| (&source.navigation, sheets.as_slice()))))?;
    NEVec::try_from_vec(registered).map(|registered| layers::apply(&mut assembly.structure, registered.as_ref(), application)).transpose()?;
    crate::saved(assembly.structure)
}

fn placed(source: &Source, merged: &mut lopdf::Document, chosen: &[(usize, ObjectId)]) -> Result<Placement, lopdf::Error> {
    #[stacksafe::stacksafe]
    fn shifted(object: &Object, relocated: &impl Fn(&ObjectId) -> Object) -> Object {
        let entries = |held: &Dictionary| held.iter().map(|(key, value)| (key.clone(), shifted(value, relocated))).collect::<Dictionary>();
        match object {
            Object::Reference(id) => relocated(id),
            Object::Array(items) => Object::Array(items.iter().map(|item| shifted(item, relocated)).collect()),
            Object::Dictionary(held) => Object::Dictionary(entries(held)),
            Object::Stream(stream) => Object::Stream(Stream { dict: entries(&stream.dict), content: stream.content.clone(), ..*stream }),
            Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(_, _) => object.clone(),
        }
    }
    #[stacksafe::stacksafe]
    fn reachable<F>(structure: &lopdf::Document, id: ObjectId, admits: &F, found: imbl::HashSet<ObjectId>) -> imbl::HashSet<ObjectId>
    where F: Fn(ObjectId, &Object) -> bool {
        match structure.objects.get(&id) {
            Some(object) if !found.contains(&id) && admits(id, object) => walked(structure, object, admits, found.update(id)),
            Some(_) | None => found,
        }
    }
    #[stacksafe::stacksafe]
    fn walked<F>(structure: &lopdf::Document, object: &Object, admits: &F, found: imbl::HashSet<ObjectId>) -> imbl::HashSet<ObjectId>
    where F: Fn(ObjectId, &Object) -> bool {
        match object {
            Object::Reference(id) => reachable(structure, *id, admits, found),
            Object::Array(items) => items.iter().fold(found, |found, item| walked(structure, item, admits, found)),
            Object::Dictionary(entries) | Object::Stream(Stream { dict: entries, .. }) => entries.iter().fold(found, |found, (_, value)| walked(structure, value, admits, found)),
            Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(_, _) => found,
        }
    }
    let structure = &source.structure;
    let inherited = |page: ObjectId| -> Result<Vec<(Vec<u8>, Object)>, lopdf::Error> {
        const INHERITED: [&[u8]; 4] = [RESOURCES, MEDIA_BOX, CROP_BOX, ROTATE];
        let node = |id: ObjectId| match structure.objects.get(&id) {
            Some(Object::Dictionary(node)) => Some(node),
            Some(_) | None => None,
        };
        let parent = |held: &Dictionary| match held.as_hashmap().get(PARENT) {
            Some(Object::Reference(parent)) => Some(*parent),
            Some(_) | None => None,
        };
        let sheet = structure.get_dictionary(page)?;
        let ancestors = iter::successors(parent(sheet).map(|id| (id, imbl::HashSet::unit(page))), |(id, path)| node(*id).and_then(parent).map(|next| (next, path.update(*id))))
            .take_while(|(id, path)| !path.contains(id))
            .filter_map(|(id, _)| node(id))
            .collect::<Vec<_>>();
        Ok(INHERITED.into_iter().filter(|key| !sheet.has(key)).filter_map(|key| ancestors.iter().find_map(|held| held.as_hashmap().get(key)).map(|value| (key.to_vec(), value.clone()))).collect())
    };
    let sheets = structure.page_iter().collect::<HashSet<_>>();
    let selected = chosen.iter().map(|&(_, page)| page).collect::<BTreeSet<_>>();
    let inheritance = selected.iter().map(|&page| inherited(page).map(|held| (page, held))).try_collect::<Vec<_>>()?;
    let admits = |id: ObjectId, object: &Object| sheets.get(&id).map_or_else(|| !matches!(object, Object::Dictionary(node) if node.has_type(PAGES)), |page| selected.contains(page));
    let admitted = structure
        .trailer
        .iter()
        .map(|(_, value)| value)
        .chain(inheritance.iter().flat_map(|(_, held)| held.iter().map(|(_, value)| value)))
        .fold(selected.iter().fold(imbl::HashSet::new(), |found, &page| reachable(structure, page, &admits, found)), |found, value| walked(structure, value, &admits, found));
    let offset = merged.max_id;
    let ceiling = admitted.iter().map(|&(number, _)| number).max().unwrap_or_default();
    merged.max_id = offset.checked_add(ceiling).ok_or(lopdf::Error::ObjectIdOverflow)?;
    let moved = |(number, generation): ObjectId| (number + offset, generation);
    let relocated = |id: &ObjectId| admitted.contains(id).then(|| moved(*id)).map_or(Object::Null, Object::Reference);
    merged.objects.extend(admitted.iter().filter_map(|&id| structure.objects.get(&id).map(|object| (moved(id), shifted(object, &relocated)))));
    inheritance
        .into_iter()
        .try_for_each(|(page, held)| merged.get_dictionary_mut(moved(page)).map(|sheet| sheet.as_hashmap_mut().extend(held.into_iter().map(|(key, value)| (key, shifted(&value, &relocated))))))?;
    Ok(Placement {
        trailer: structure.trailer.iter().map(|(key, value)| (key.clone(), shifted(value, &relocated))).collect(),
        pages: chosen.iter().map(|&(_, page)| moved(page)).collect(),
        groups: source.groups.iter().filter(|(id, _)| admitted.contains(id)).map(|(id, group)| (moved(*id), group.clone())).collect(),
    })
}

fn annotations(assembly: &Assembly, page: ObjectId) -> Result<Vec<ObjectId>, lopdf::Error> {
    Ok(entry(&assembly.structure, assembly.structure.get_dictionary(page)?, ANNOTS)?
        .map(Object::as_array)
        .transpose()?
        .into_iter()
        .flatten()
        .filter_map(|element| match element {
            Object::Reference(id) => Some(*id),
            Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(_, _) | Object::Array(_) | Object::Dictionary(_) | Object::Stream(_) => None,
        })
        .collect())
}

#[stacksafe::stacksafe]
fn retained(assembly: &mut Assembly, root: ObjectId, widgets: &HashSet<ObjectId>, path: &imbl::HashSet<ObjectId>) -> Result<bool, lopdf::Error> {
    (!path.contains(&root)).ok_or(lopdf::Error::ReferenceCycle(root))?;
    let path = path.update(root);
    match entry(&assembly.structure, assembly.structure.get_dictionary(root)?, KIDS)?.map(Object::as_array).transpose()?.cloned() {
        None => Ok(widgets.contains(&root)),
        Some(kids) => {
            let kept =
                kids.into_iter().map(|kid| Ok::<_, lopdf::Error>(retained(assembly, kid.as_reference()?, widgets, &path)?.then_some(kid))).filter_map(Result::transpose).try_collect::<Vec<_>>()?;
            let keep = !kept.is_empty() || widgets.contains(&root);
            assembly.structure.get_dictionary_mut(root)?.set(KIDS, kept);
            Ok(keep)
        }
    }
}

fn tagging(assembly: &mut Assembly, catalog: &Dictionary, sheets: &[(ObjectId, ObjectId)], base: i64, root: ObjectId) -> Result<Option<Tagging>, lopdf::Error> {
    #[stacksafe::stacksafe]
    fn marked(structure: &mut lopdf::Document, held: &HashSet<ObjectId>, root: ObjectId, page: Option<bool>, path: &imbl::HashSet<ObjectId>) -> Result<bool, lopdf::Error> {
        let placed = |holder: &Dictionary, inherited: Option<bool>| match holder.as_hashmap().get(PG) {
            Some(Object::Reference(sheet)) => Some(held.contains(sheet)),
            Some(_) => Some(false),
            None => inherited,
        };
        (!path.contains(&root)).ok_or(lopdf::Error::ReferenceCycle(root))?;
        let path = path.update(root);
        let node = structure.get_dictionary(root)?;
        let here = placed(node, page);
        let items = entry(structure, node, K)?.cloned().map(|content| match content {
            Object::Array(items) => Either::Left(items.into_iter()),
            single @ (Object::Null
            | Object::Boolean(_)
            | Object::Integer(_)
            | Object::Real(_)
            | Object::Name(_)
            | Object::String(_, _)
            | Object::Dictionary(_)
            | Object::Stream(_)
            | Object::Reference(_)) => Either::Right(iter::once(single)),
        });
        match items {
            None => Ok(here != Some(false)),
            Some(items) => {
                let kept = items
                    .map(|item| {
                        let keep = match (&item, resolved(structure, &item)?) {
                            (Object::Integer(_), _) => here == Some(true),
                            (Object::Dictionary(reference), _) => placed(reference, here) == Some(true),
                            (Object::Reference(_), Object::Dictionary(reference)) if reference.has_type(b"MCR") || reference.has_type(OBJR) => placed(reference, here) == Some(true),
                            (Object::Reference(element), Object::Dictionary(_)) => marked(structure, held, *element, here, &path)?,
                            _ => false,
                        };
                        Ok::<_, lopdf::Error>(keep.then_some(item))
                    })
                    .filter_map(Result::transpose)
                    .try_collect::<Vec<_>>()?;
                let keep = !kept.is_empty();
                structure.get_dictionary_mut(root)?.set(K, kept);
                Ok(keep)
            }
        }
    }
    nested(&assembly.structure, catalog, &[STRUCT_TREE_ROOT])?
        .cloned()
        .map(|tree| {
            let numbers = nested(&assembly.structure, &tree, &[PARENT_TREE])?
                .map(|numbers| crate::leaves(&assembly.structure, numbers, NUMS, &Object::as_i64))
                .transpose()?
                .unwrap_or_default()
                .into_iter()
                .collect::<BTreeMap<_, _>>();
            let declared = entry(&assembly.structure, &tree, PARENT_TREE_NEXT_KEY)?.map(Object::as_i64).transpose()?;
            let span = iter::chain(numbers.keys().next_back().map(|&key| i64::try_from(i128::from(key) + 1)).transpose()?, declared).max().unwrap_or_default();
            let originals = sheets.iter().filter(|(original, page)| original == page).map(|&(page, _)| page).collect::<Vec<_>>();
            let annotated = originals.iter().map(|&page| annotations(assembly, page)).try_collect::<Vec<_>>()?.concat();
            let forms = originals.iter().try_fold(imbl::OrdSet::new(), |found, &page| {
                nested(&assembly.structure, assembly.structure.get_dictionary(page)?, &[RESOURCES])?.into_iter().try_fold(found, |known, resources| super::forms(&assembly.structure, resources, known))
            })?;
            let numbered = originals
                .iter()
                .map(|&id| (id, STRUCT_PARENTS))
                .chain(annotated.iter().map(|&id| (id, STRUCT_PARENT)))
                .chain(forms.iter().map(|&id| (id, STRUCT_PARENTS)))
                .map(|(id, key)| match assembly.structure.get_object_mut(id)? {
                    Object::Dictionary(holder) | Object::Stream(Stream { dict: holder, .. }) =>
                        holder.as_hashmap().get(key).map(Object::as_i64).transpose()?.map_or(Ok::<_, lopdf::Error>(None), |own| {
                            let shifted = i64::try_from(i128::from(own) + i128::from(base))?;
                            holder.set(key, shifted);
                            Ok(numbers.get(&own).map(|value| (shifted, value.clone())))
                        }),
                    Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(_, _) | Object::Array(_) | Object::Reference(_) => Ok(None),
                })
                .filter_map(Result::transpose)
                .try_collect::<Vec<_>>()?;
            let kids = entry(&assembly.structure, &tree, K)?.cloned().map_or_else(Vec::new, |content| match content {
                Object::Array(kids) => kids,
                single @ (Object::Null
                | Object::Boolean(_)
                | Object::Integer(_)
                | Object::Real(_)
                | Object::Name(_)
                | Object::String(_, _)
                | Object::Dictionary(_)
                | Object::Stream(_)
                | Object::Reference(_)) => vec![single],
            });
            let tops = kids
                .into_iter()
                .filter_map(|kid| match kid {
                    Object::Reference(element) => Some(element),
                    Object::Null
                    | Object::Boolean(_)
                    | Object::Integer(_)
                    | Object::Real(_)
                    | Object::Name(_)
                    | Object::String(_, _)
                    | Object::Array(_)
                    | Object::Dictionary(_)
                    | Object::Stream(_) => None,
                })
                .map(|element| marked(&mut assembly.structure, &assembly.held, element, None, &imbl::HashSet::new()).map(|keep| keep.then_some(element)))
                .filter_map(Result::transpose)
                .try_collect::<Vec<_>>()?;
            tops.iter().try_for_each(|&element| assembly.structure.get_dictionary_mut(element).map(|node| node.set(P, root)))?;
            Ok::<_, lopdf::Error>(Tagging { kids: tops.into_iter().map(Object::Reference).collect(), numbers: numbered, span, tree })
        })
        .transpose()
}
