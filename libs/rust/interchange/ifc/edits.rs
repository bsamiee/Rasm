use core::hash::Hash;
use core::{iter, ptr};
use std::borrow::Cow;
use std::collections::HashSet;
use std::sync::Arc;

use indexmap::IndexMap;
use indexmap::map::Entry;
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use serde_json::value::Serializer;
use validated::Validated;

use crate::composition::{self, Subject};
use crate::model::{descend, reached};
use crate::schemas::{self, DataType, Schema, ValueDescription};
use crate::{Composed, Header, IfcError, Import, Layer, Model, Node, Path, Value};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OVERLAYS]

pub fn overlay<I>(model: &Model, header: Header, schemas: &IndexMap<Box<str>, Schema>, imports: Vec<Import>, nodes: I) -> Result<Layer, NEVec<IfcError>>
where I: IntoIterator<Item = Node<Value>> {
    let described = iter::chain(&model.schemas, schemas).map(|(id, schema)| (&**id, schema)).collect::<IndexMap<_, _>>();
    let decode = schemas::decoder(described.iter().map(|(&id, &schema)| (id, schema)));
    let (data, refused) = composition::transcoded(composition::flatten(nodes), |node, id, value: Value| {
        serde_path_to_error::serialize(&value, Serializer)
            .map_err(|source| IfcError::Invalid { node: node.clone(), attribute: id.into(), source })
            .and_then(|json| decode(node, id, &json).map(|_| json))
    });
    NEVec::try_from_vec(refused).map_or_else(
        || {
            let data = data.into_values().collect::<Vec<_>>();
            Ok(Layer { header, imports, schemas: reachable(&described, &data, schemas.keys().map(|id| &**id)), data })
        },
        Err,
    )
}

pub fn merge(header: Header, base: &Layer, left: &Layer, right: &Layer) -> Result<Layer, NEVec<IfcError>> {
    fn merged<K, T>(
        path: &Path,
        subject: impl Fn(&K) -> Subject,
        base: Option<&IndexMap<K, Option<T>>>,
        left: Option<&IndexMap<K, Option<T>>>,
        right: Option<&IndexMap<K, Option<T>>>,
    ) -> Validated<IndexMap<K, Option<T>>, IfcError>
    where
        K: Hash + Eq + Clone,
        T: PartialEq + Clone,
    {
        keys(left, right)
            .filter_map(|key| {
                let (stated, ours, theirs) = (base.and_then(|held| held.get(key)), left.and_then(|held| held.get(key)), right.and_then(|held| held.get(key)));
                match (ours, theirs) {
                    (ours, theirs) if ours == theirs || theirs == stated => Ok(ours),
                    (ours, theirs) if ours == stated => Ok(theirs),
                    _ => Err(IfcError::Conflict { path: path.clone(), opinion: subject(key) }),
                }
                .map(|chosen| chosen.map(|chosen| (key.clone(), chosen.clone())))
                .transpose()
            })
            .collect()
    }
    let (held, ours, theirs) = (borrowed(base), borrowed(left), borrowed(right));
    let data = keys(Some(&ours), Some(&theirs))
        .map(|&path| {
            let (stated, left_node, right_node) = (held.get(path), ours.get(path), theirs.get(path));
            let children = merged(path, |name| Subject::Child(name.clone()), stated.map(|node| &node.children), left_node.map(|node| &node.children), right_node.map(|node| &node.children));
            let inherits = merged(path, |name| Subject::Inherit(name.clone()), stated.map(|node| &node.inherits), left_node.map(|node| &node.inherits), right_node.map(|node| &node.inherits));
            let attributes = merged(path, |id| Subject::Attribute(id.clone()), stated.map(|node| &node.attributes), left_node.map(|node| &node.attributes), right_node.map(|node| &node.attributes));
            children.map3(inherits, attributes, |children, inherits, attributes| Node { path: path.clone(), children, inherits, attributes })
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?;
    Ok(Layer {
        header,
        imports: iter::chain(&left.imports, &right.imports).unique_by(|import| &import.uri).cloned().collect(),
        schemas: iter::chain(&left.schemas, &right.schemas).map(|(id, schema)| (id.clone(), schema.clone())).collect(),
        data,
    })
}

// --- [DIFFS]

#[must_use]
pub fn diff(before: &Layer, after: &Layer) -> Layer {
    fn changed<K, T>(before: Option<&IndexMap<K, Option<T>>>, after: Option<&IndexMap<K, Option<T>>>) -> IndexMap<K, Option<T>>
    where
        K: Hash + Eq + Clone,
        T: PartialEq + Clone,
    {
        keys(before, after)
            .filter_map(|key| {
                let restated = after.and_then(|opinions| opinions.get(key));
                (before.and_then(|opinions| opinions.get(key)) != restated).then(|| (key.clone(), restated.cloned().flatten()))
            })
            .collect()
    }
    let (base, revised) = (borrowed(before), borrowed(after));
    let data = keys(Some(&base), Some(&revised))
        .flat_map(|&path| {
            let (stated, restated) = (base.get(path), revised.get(path));
            let children = changed(stated.map(|node| &node.children), restated.map(|node| &node.children));
            let attributes = changed(stated.map(|node| &node.attributes), restated.map(|node| &node.attributes));
            let (held, listed) = (stated.map(|node| &node.inherits), restated.map(|node| &node.inherits));
            let kept = iter::zip(held.into_iter().flatten(), listed.into_iter().flatten()).take_while(|((left, _), (right, _))| left == right).count();
            let moved = || listed.into_iter().flatten().skip(kept);
            let cleared = moved().filter(|&(name, _)| held.is_some_and(|names| names.contains_key(name))).map(|(name, _)| (name.clone(), None)).collect();
            let inherits = changed(held, listed)
                .into_iter()
                .filter(|(name, _)| listed.and_then(|names| names.get_index_of(name)).is_none_or(|index| index < kept))
                .chain(moved().map(|(name, target)| (name.clone(), target.clone())))
                .collect();
            [Node { inherits: cleared, ..Node::new(path.clone()) }, Node { children, inherits, attributes, ..Node::new(path.clone()) }]
        })
        .filter(|node| !(node.children.is_empty() && node.inherits.is_empty() && node.attributes.is_empty()))
        .collect::<Vec<_>>();
    let revised_schemas = after.schemas.iter().map(|(id, schema)| (&**id, schema)).collect::<IndexMap<_, _>>();
    let restated = after.schemas.iter().filter(|&(id, schema)| before.schemas.get(id) != Some(schema)).map(|(id, _)| &**id);
    Layer {
        header: after.header.clone(),
        imports: after.imports.iter().filter(|import| !before.imports.contains(import)).cloned().collect(),
        schemas: reachable(&revised_schemas, &data, restated),
        data,
    }
}

#[must_use]
pub fn effective_diff(before: &Model, after: &Model) -> Vec<Node<Value>> {
    fn occurrence<'model>(before: &'model Model, after: &'model Model, nodes: [Option<&'model Arc<Composed>>; 2]) -> Option<[Option<&'model Arc<Composed>>; 2]> {
        match nodes {
            [_, None] => None,
            [Some(previous), Some(child)] if Arc::ptr_eq(previous, child) => None,
            [previous, Some(child)] => {
                let prototype = descend(&after.heads, &child.path);
                let carried = previous.filter(|node| !descend(&before.heads, &node.path).is_some_and(|source| Arc::ptr_eq(source, node)));
                let canonical = prototype.is_some_and(|source| Arc::ptr_eq(source, child));
                let baseline = carried.or(previous.filter(|node| node.path == child.path)).or(prototype);
                (!canonical || carried.is_some()).then_some([baseline, Some(child)])
            }
        }
    }
    let mut pending = keys(Some(&before.heads), Some(&after.heads))
        .filter_map(|head| {
            let nodes @ [left, right] = [before, after].map(|model| model.heads.get(head));
            (!left.zip(right).is_some_and(|(left, right)| Arc::ptr_eq(left, right))).then(|| (Path(NEVec::new(head.clone())), nodes))
        })
        .collect::<Vec<_>>();
    iter::from_fn(move || {
        let (path, nodes) = pending.pop()?;
        let [attributes, revised] = nodes.map(|node| node.map(|node| &node.attributes));
        let changed = keys(attributes, revised)
            .filter_map(|id| {
                let current = revised.and_then(|entries| entries.get(id));
                (attributes.and_then(|entries| entries.get(id)) != current).then(|| (id.clone(), current.map(Arc::as_ref).cloned()))
            })
            .collect();
        let [children, listed] = nodes.map(|node| node.map(|node| &node.children));
        let targets = keys(children, listed)
            .filter_map(|name| {
                let previous = children.and_then(|entries| entries.get(name));
                let current = listed.and_then(|entries| entries.get(name));
                pending.extend(occurrence(before, after, [previous, current]).map(|pair| (path.child(name.clone()), pair)));
                let from = previous.map(|node| &node.path);
                let to = current.map(|node| &node.path);
                (from != to).then(|| (name.clone(), to.cloned()))
            })
            .collect();
        Some(Node { children: targets, attributes: changed, ..Node::new(path) })
    })
    .filter(|node| !(node.children.is_empty() && node.attributes.is_empty()))
    .collect()
}

// --- [SHARED]

fn keys<'map, K, T>(first: Option<&'map IndexMap<K, T>>, second: Option<&'map IndexMap<K, T>>) -> impl Iterator<Item = &'map K>
where K: Hash + Eq {
    first.into_iter().flat_map(IndexMap::keys).chain(second.into_iter().flat_map(IndexMap::keys).filter(move |&key| first.is_none_or(|first| !first.contains_key(key))))
}

fn borrowed(layer: &Layer) -> IndexMap<&Path, Cow<'_, Node>> {
    let mut flattened = IndexMap::<&Path, Cow<'_, Node>>::new();
    layer.data.iter().for_each(|node| match flattened.entry(&node.path) {
        Entry::Occupied(mut entry) => entry.get_mut().to_mut().apply(node.clone()),
        Entry::Vacant(entry) => drop(entry.insert(Cow::Borrowed(node))),
    });
    flattened
}

fn reachable<'held, V>(schemas: &IndexMap<&'held str, &'held Schema>, data: &'held [Node<V>], restated: impl IntoIterator<Item = &'held str>) -> IndexMap<Box<str>, Schema> {
    let written = data.iter().flat_map(|node| node.attributes.iter().filter_map(|(id, value)| value.is_some().then_some(&**id)));
    let reached = reached(
        written.chain(restated).map(Either::<_, &ValueDescription>::Left),
        |node| node.map_right(ptr::from_ref),
        |node| {
            let description = node.right();
            let nested = description.into_iter().flat_map(|value| {
                let (element, fields) = match &value.data_type {
                    DataType::Array { restrictions } => (Some(&restrictions.value), None),
                    DataType::Object { restrictions } => (None, restrictions.as_ref()),
                    DataType::Real { .. } | DataType::Boolean | DataType::Integer | DataType::String | DataType::DateTime | DataType::Enum { .. } | DataType::Reference | DataType::Blob =>
                        (None, None),
                };
                iter::chain(element, fields.into_iter().flat_map(|fields| fields.values.values()))
            });
            iter::chain(node.left().and_then(|id| schemas.get(id)).map(|schema| &schema.value), nested)
                .map(Either::Right)
                .chain(description.into_iter().flat_map(|description| &description.inherits).map(|id| Either::Left(&**id)))
        },
    )
    .filter_map(Either::left)
    .collect::<HashSet<_>>();
    schemas.iter().filter(|&(&id, _)| reached.contains(id)).map(|(&id, &schema)| (Box::from(id), schema.clone())).collect()
}
