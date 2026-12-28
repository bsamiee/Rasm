use std::collections::{BTreeMap, HashSet};

use hayro_syntax::object::dict::keys::{ACRO_FORM, CO, COLORSPACE, DA, DR, EXT_G_STATE, FIELDS, FONT, FT, KIDS, NEED_APPEARANCES, PATTERN, PROPERTIES, Q, SHADING, SUBTYPE, T, WIDGET, XFA, XOBJECT};
use itertools::Itertools as _;
use lopdf::content::Content;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, text_string};

use super::{Assembly, annotations};
use crate::objects::trees::unique;
use crate::objects::{entry, nested, place, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
struct Resources(BTreeMap<Vec<u8>, BTreeMap<Vec<u8>, Vec<u8>>>);

struct Fields<'assembly, 'source> {
    structure: &'assembly mut lopdf::Document,
    occupied: &'assembly mut HashSet<String>,
    resources: &'source Resources,
    renames: BTreeMap<String, String>,
    seen: HashSet<ObjectId>,
}

impl Fields<'_, '_> {
    #[stacksafe::stacksafe]
    fn rewrite(&mut self, id: ObjectId, prefixes: [&str; 2]) -> Result<(), lopdf::Error> {
        self.seen.insert(id).then(|| {
            let structure = &mut *self.structure;
            let mut node = structure.get_dictionary(id)?.clone();
            let path = match entry(structure, &node, T)?.map(decode_text_string).transpose()? {
                Some(partial) => {
                    let input = qualified(prefixes[0], &partial);
                    let output = match self.renames.get(&input) {
                        Some(assigned) => assigned.clone(),
                        None => {
                            let name = unique(&partial, |key| self.occupied.contains(&qualified(prefixes[1], key)), |name, ordinal| format!("{name}+{ordinal}"))?;
                            self.renames.insert(input.clone(), name.clone());
                            name
                        }
                    };
                    let full = qualified(prefixes[1], &output);
                    self.occupied.insert(full.clone());
                    (partial != output).then(|| node.set(T, text_string(&output)));
                    [input, full]
                }
                None => prefixes.map(str::to_owned),
            };
            entry(structure, &node, DA)?.map(|appearance| self.resources.appearance(appearance)).transpose()?.flatten().map(|appearance| node.set(DA, appearance));
            let children = entry(structure, &node, KIDS)?.map(Object::as_array).transpose()?.cloned();
            structure.set_object(id, node);
            children.into_iter().flatten().try_for_each(|child| self.rewrite(child.as_reference()?, path.each_ref().map(String::as_str)))
        }).transpose().map(|_| ())
    }
}

impl Resources {
    fn merge(structure: &lopdf::Document, input: &Dictionary, output: &mut Dictionary) -> Result<Self, lopdf::Error> {
        let mut renames = Self::default();
        nested(structure, input, &[DR])?.into_iter().flat_map(Dictionary::iter).try_for_each(|(kind, value)| {
            match resolved(structure, value)? {
                Object::Dictionary(resources) => {
                    let target = output.as_hashmap_mut().entry(kind.clone()).or_insert_with(|| Object::Dictionary(Dictionary::new())).as_dict_mut()?;
                    resources.iter().try_for_each(|(key, value)| {
                        let assigned = unique(key, |name| target.as_hashmap().get(name).is_some_and(|present| present != value), |key, ordinal| {
                            [key.as_slice(), format!("_{ordinal}").as_bytes()].concat()
                        })?;
                        (assigned != *key).then(|| renames.0.entry(kind.clone()).or_default().insert(key.clone(), assigned.clone()));
                        target.set(assigned, value.clone());
                        Ok::<_, lopdf::Error>(())
                    })
                }
                _ => {
                    output.as_hashmap_mut().entry(kind.clone()).or_insert_with(|| value.clone());
                    Ok(())
                }
            }
        })?;
        Ok(renames)
    }

    fn appearance(&self, value: &Object) -> Result<Option<Object>, lopdf::Error> {
        (!self.0.is_empty()).then(|| {
            let mut appearance = Content::decode_strict(value.as_str()?)?;
            let changed = appearance.operations.iter_mut().map(|operation| {
                let resource = match (operation.operator.as_str(), operation.operands.as_mut_slice()) {
                    ("Tf", [Object::Name(name), _]) => Some((FONT, name)),
                    ("gs", [Object::Name(name)]) => Some((EXT_G_STATE, name)),
                    ("CS" | "cs", [Object::Name(name)]) => Some((COLORSPACE, name)),
                    ("SCN" | "scn", [.., Object::Name(name)]) => Some((PATTERN, name)),
                    ("Do", [Object::Name(name)]) => Some((XOBJECT, name)),
                    ("sh", [Object::Name(name)]) => Some((SHADING, name)),
                    ("BDC" | "DP", [_, Object::Name(name)]) => Some((PROPERTIES, name)),
                    _ => None,
                };
                resource.and_then(|(kind, name)| self.0.get(kind)?.get(name).map(|replacement| name.clone_from(replacement))).is_some()
            }).reduce(|left, right| left || right).unwrap_or_default();
            changed.then(|| appearance.encode().map(Object::string_literal)).transpose()
        }).transpose().map(Option::flatten)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn merge(assembly: &mut Assembly, catalogs: &[Dictionary]) -> Result<Option<Dictionary>, lopdf::Error> {
    let widgets = assembly.held.iter().map(|&page| annotations(&assembly.structure, page)).flatten_ok().collect::<Result<HashSet<_>, _>>()?;
    let forms = catalogs.iter().filter_map(|catalog| nested(&assembly.structure, catalog, &[ACRO_FORM]).transpose()).map(|form| form.cloned()).collect::<Result<Vec<_>, _>>()?;
    let mut occupied = HashSet::new();
    let mut resources = Dictionary::new();
    let mut retained = BTreeMap::new();
    let mut fields = Vec::new();
    let mut order = Vec::new();
    let mut needs_appearance = false;
    let mut merged = None;

    forms.into_iter().try_for_each(|form| {
        let structure = &mut assembly.structure;
        let roots = entry(structure, &form, FIELDS)?.map(Object::as_array).transpose()?.cloned().unwrap_or_default();
        let imported = roots.into_iter().map(|root| {
            let id = root.as_reference()?;
            retain(structure, id, &widgets, &mut retained).map(|keep| keep.then_some(id))
        }).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
        (!imported.is_empty()).then(|| {
            let renames = Resources::merge(structure, &form, &mut resources)?;
            let quadding = entry(structure, &form, Q)?.cloned().unwrap_or(Object::Integer(0));
            let appearance = entry(structure, &form, DA)?.cloned();
            let mut group = Fields { structure, occupied: &mut occupied, resources: &renames, renames: BTreeMap::new(), seen: HashSet::new() };
            imported.iter().try_for_each(|&id| {
                let root = group.structure.get_dictionary_mut(id)?;
                root.as_hashmap_mut().entry(Q.to_vec()).or_insert_with(|| quadding.clone());
                appearance.as_ref().map(|value| root.as_hashmap_mut().entry(DA.to_vec()).or_insert_with(|| value.clone()));
                group.rewrite(id, ["", ""])
            })?;
            order.extend(entry(structure, &form, CO)?.map(Object::as_array).transpose()?.into_iter().flatten().filter(|field| matches!(field, Object::Reference(id) if retained.get(id) == Some(&Some(true)))).cloned());
            needs_appearance |= matches!(entry(structure, &form, NEED_APPEARANCES)?, Some(Object::Boolean(true)));
            merged.get_or_insert(form);
            fields.extend(imported.into_iter().map(Object::Reference));
            Ok::<_, lopdf::Error>(())
        }).transpose().map(|_| ())
    })?;
    Ok(merged.map(|mut form: Dictionary| {
        drop(form.remove(XFA));
        form.set(FIELDS, fields);
        [
            (DR, (!resources.is_empty()).then(|| resources.into())),
            (CO, (!order.is_empty()).then_some(Object::Array(order))),
            (NEED_APPEARANCES, needs_appearance.then_some(Object::Boolean(true))),
        ].into_iter().for_each(|(key, value)| place(&mut form, key, value));
        form
    }))
}

#[stacksafe::stacksafe]
fn retain(structure: &mut lopdf::Document, field: ObjectId, widgets: &HashSet<ObjectId>, found: &mut BTreeMap<ObjectId, Option<bool>>) -> Result<bool, lopdf::Error> {
    match found.get(&field).copied() {
        Some(value) => value.ok_or(lopdf::Error::ReferenceCycle(field)),
        None => {
            found.insert(field, None);
            let node = structure.get_dictionary(field)?;
            let children = entry(structure, node, KIDS)?.map(Object::as_array).transpose()?.cloned();
            let data = children.is_none() && !matches!(entry(structure, node, SUBTYPE)?, Some(Object::Name(name)) if name == WIDGET) && (node.has(FT) || node.has(T));
            let children = children.map(|children| {
                children.into_iter().map(|child| retain(structure, child.as_reference()?, widgets, found).map(|keep| keep.then_some(child))).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()
            }).transpose()?;
            let keep = data || widgets.contains(&field) || children.as_ref().is_some_and(|children| !children.is_empty());
            place(structure.get_dictionary_mut(field)?, KIDS, children.filter(|children| !children.is_empty()).map(Object::Array));
            found.insert(field, Some(keep));
            Ok(keep)
        }
    }
}

fn qualified(parent: &str, name: &str) -> String { match parent { "" => name.to_owned(), _ => format!("{parent}.{name}") } }
