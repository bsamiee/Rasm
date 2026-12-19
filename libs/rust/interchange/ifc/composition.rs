use core::iter;
use std::sync::Arc;

use hashbrown::HashMap;
use indexmap::map::Entry;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use petgraph::algo::{kosaraju_scc, toposort};
use petgraph::graph::DiGraph;
use petgraph::graphmap::DiGraphMap;
use validated::Validated;

use crate::model::descend;
use crate::{Composed, Header, IfcError, Layer, Model, Name, Node, Path, Value, schemas};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Subject<N = Name, A = Box<str>> {
    #[display("child {_0}")]
    Child(N),
    #[display("inherit {_0}")]
    Inherit(N),
    #[display("attribute {_0}")]
    Attribute(A),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FEDERATION]

#[must_use]
pub fn federate(layers: NEVec<Layer>) -> Layer {
    let (Layer { header, schemas: strongest, data: stated, .. }, weaker) = layers.into_nonempty_iter().next();
    let mut schemas = IndexMap::new();
    let data = flatten(
        weaker
            .rev()
            .flat_map(|Layer { schemas: declared, data, .. }| {
                schemas.extend(declared);
                data
            })
            .chain(stated),
    )
    .into_values()
    .collect();
    schemas.extend(strongest);
    Layer { header, imports: Vec::new(), schemas, data }
}

#[must_use]
pub fn opinions(layers: &NEVec<Layer>) -> IndexMap<(&Path, Subject<&Name, &str>), NEVec<(&Header, Option<Either<&Path, &serde_json::Value>>)>> {
    let mut held = IndexMap::<_, NEVec<_>>::new();
    layers
        .iter()
        .flat_map(|layer| {
            layer.data.iter().rev().flat_map(move |node| {
                let children = node.children.iter().map(|(name, target)| (Subject::Child(name), target.as_ref().map(Either::Left)));
                let inherits = node.inherits.iter().map(|(name, target)| (Subject::Inherit(name), target.as_ref().map(Either::Left)));
                let attributes = node.attributes.iter().map(|(id, value)| (Subject::Attribute(&**id), value.as_ref().map(Either::Right)));
                children.chain(inherits).chain(attributes).map(move |(subject, stated)| ((&node.path, subject), (&layer.header, stated)))
            })
        })
        .for_each(|(key, opinion)| {
            held.entry(key).and_modify(|stated| stated.push(opinion)).or_insert_with(|| NEVec::new(opinion));
        });
    held
}

pub fn conflicts(layers: &NEVec<Layer>) -> impl Iterator<Item = ((&Path, Subject<&Name, &str>), NEVec<(&Header, Option<Either<&Path, &serde_json::Value>>)>)> {
    opinions(layers).into_iter().filter(|(_, stated)| stated.iter().any(|(_, opinion)| *opinion != stated.first().1))
}

#[must_use]
pub(crate) fn flatten<V, I>(nodes: I) -> IndexMap<Path, Node<V>>
where I: IntoIterator<Item = Node<V>> {
    let mut flattened = IndexMap::<Path, Node<V>>::new();
    nodes.into_iter().for_each(|node| match flattened.entry(node.path.clone()) {
        Entry::Occupied(mut entry) => entry.get_mut().apply(node),
        Entry::Vacant(entry) => drop(entry.insert(node)),
    });
    flattened
}

pub(crate) fn transcoded<V, U>(nodes: impl IntoIterator<Item = (Path, Node<V>)>, value: impl Fn(&Path, &str, V) -> Result<U, IfcError>) -> (IndexMap<Path, Node<U>>, Vec<IfcError>) {
    let mut refused = Vec::new();
    let held = nodes
        .into_iter()
        .map(|(key, Node { path, children, inherits, attributes })| {
            let attributes = attributes
                .into_iter()
                .filter_map(|(id, opinion)| match opinion.map(|stated| value(&path, &id, stated)).transpose() {
                    Ok(opinion) => Some((id, opinion)),
                    Err(failure) => {
                        refused.push(failure);
                        None
                    }
                })
                .collect();
            (key, Node { path, children, inherits, attributes })
        })
        .collect();
    (held, refused)
}

// --- [COMPOSITION]

pub fn compose(layers: NEVec<Layer>) -> Result<Model, NEVec<IfcError>> {
    let (model, failures) = compose_partial(layers);
    NEVec::try_from_vec(failures).map_or(Ok(model), Err)
}

#[must_use]
pub fn compose_partial(layers: NEVec<Layer>) -> (Model, Vec<IfcError>) {
    fn targets<V>(node: &Node<V>) -> impl Iterator<Item = &Path> { node.inherits.values().chain(node.children.values()).flatten() }

    fn intra_order<'opinions>(head: &Name, paths: &[&'opinions Path], opinions: &'opinions IndexMap<Path, Node<Arc<Value>>>) -> Option<Vec<&'opinions [Name]>> {
        let references = paths.iter().copied().flat_map(|path| targets(&opinions[path]).filter(move |target| target.head() == head).map(move |target| (path, target))).collect::<Vec<_>>();
        let prefixes = paths
            .iter()
            .copied()
            .chain(references.iter().map(|&(_, target)| target))
            .flat_map(|path| {
                let names = path.0.iter().as_slice();
                (1..=names.len()).map(move |length| &names[..length])
            })
            .collect::<IndexSet<_>>();
        match &references {
            [] => Some(prefixes.into_iter().collect()),
            [_, ..] => {
                let mut local = DiGraph::<_, ()>::with_capacity(2 * prefixes.len(), 3 * prefixes.len() + references.len());
                let nodes = prefixes.into_iter().map(|path| (path, (local.add_node(Some(path)), local.add_node(None)))).collect::<IndexMap<_, _>>();
                local.extend_with_edges(nodes.iter().flat_map(|(&path, &(place, subtree))| {
                    let parent = path.split_last().and_then(|(_, prefix)| nodes.get(prefix));
                    iter::once((subtree, place)).chain(parent.into_iter().flat_map(move |&(parent, enclosing)| [(place, parent), (enclosing, subtree)]))
                }));
                local.extend_with_edges(references.into_iter().map(|(from, to)| (nodes[from.0.iter().as_slice()].0, nodes[to.0.iter().as_slice()].1)));
                toposort(&local, None).ok().map(|order| order.into_iter().rev().filter_map(|node| local[node]).collect())
            }
        }
    }

    fn resolved(head: &Name, root: &Arc<Composed>, heads: &IndexMap<Name, Arc<Composed>>, target: &Path) -> Result<Arc<Composed>, IfcError> {
        let (_, names) = target.0.split_first();
        let found = match target.head() {
            owner if owner == head => names.iter().try_fold(root, |node, name| node.children.get(name)),
            _ => descend(heads, target),
        };
        found.cloned().ok_or_else(|| IfcError::Missing { path: target.clone() })
    }

    fn apply(root: &mut Arc<Composed>, heads: &IndexMap<Name, Arc<Composed>>, current: &[Name], opinion: &Node<Arc<Value>>) -> Result<(), NEVec<IfcError>> {
        let Node { path, children: listed, inherits, attributes: written } = opinion;
        let resolve = |target: &Path| resolved(path.head(), root, heads, target);
        let sources = inherits.values().flatten().map(resolve).collect::<Validated<Vec<_>, _>>();
        let children = listed.iter().filter_map(|(name, target)| target.as_ref().map(|target| resolve(target).map(|child| (name.clone(), child)))).collect::<Validated<Vec<_>, _>>();
        let (origins, links) = sources.map2(children, |origins, links| (origins, links)).ok()?;
        let edited = (!origins.is_empty() || !listed.is_empty() || !written.is_empty()).then(|| current.iter().try_fold(root, |node, name| Arc::make_mut(node).children.get_mut(name))).flatten();
        edited.map(Arc::make_mut).map_or(Ok(()), |node| {
            let kept_child = |name: &Name| listed.get(name).is_none_or(Option::is_some);
            let kept_attribute = |id: &str| written.get(id).is_none_or(Option::is_some);
            node.children.retain(|name, _| kept_child(name));
            node.children.extend(origins.iter().flat_map(|source| &source.children).filter(|(name, _)| kept_child(name)).map(|(name, child)| (name.clone(), child.clone())).chain(links));
            node.attributes.retain(|id, _| kept_attribute(id));
            node.attributes.extend(
                origins
                    .iter()
                    .flat_map(|source| &source.attributes)
                    .filter(|(id, _)| kept_attribute(id))
                    .chain(written.iter().filter_map(|(id, value)| Some(id).zip(value.as_ref())))
                    .map(|(id, value)| (id.clone(), value.clone())),
            );
            Ok(())
        })
    }

    fn occurrence(
        head: &Name,
        order: &[&[Name]],
        mut root: Arc<Composed>,
        heads: &IndexMap<Name, Arc<Composed>>,
        opinions: &IndexMap<Path, Node<Arc<Value>>>,
        stated: &HashMap<&[Name], IndexSet<&Name>>,
    ) -> Result<Arc<Composed>, NEVec<IfcError>> {
        let failures = order
            .iter()
            .map(|&path| -> Result<Vec<_>, NEVec<IfcError>> {
                let (opinion, below) = (opinions.get(path), stated.get(path));
                let current = &path[1..];
                opinion.map(|opinion| apply(&mut root, heads, current, opinion)).transpose()?;
                let placed = below.and_then(|names| current.iter().try_fold(&root, |node, name| node.children.get(name)).map(|node| (names, node)));
                let listed = |name| opinion.is_some_and(|opinion| opinion.children.contains_key(name));
                Ok(placed
                    .into_iter()
                    .flat_map(|(names, node)| names.iter().filter(move |&&name| !node.children.contains_key(name) && !listed(name)))
                    .map(|&name| IfcError::Missing { path: Path(NEVec::from((head.clone(), iter::chain(current, [name]).cloned().collect()))) })
                    .collect())
            })
            .flat_map(|result| result.unwrap_or_else(Vec::from))
            .collect();
        NEVec::try_from_vec(failures).map_or(Ok(root), Err)
    }
    let Layer { schemas, data, .. } = federate(layers);
    let decode = schemas::decoder(schemas.iter().map(|(id, schema)| (&**id, schema)));
    let (opinions, refused) = transcoded(data.into_iter().map(|node| (node.path.clone(), node)), move |path, id, value: serde_json::Value| decode(path, id, &value).map(Arc::new));
    let mut stated = HashMap::<_, IndexSet<_>>::new();
    opinions.keys().for_each(|path| {
        iter::successors(path.0.iter().as_slice().split_last(), |&(_, parent)| parent.split_last())
            .take_while(|&(name, parent)| !parent.is_empty() && stated.entry(parent).or_default().insert(name))
            .for_each(drop)
    });
    let intra = opinions.keys().map(|path| (path.head(), path)).into_group_map();
    let mut graph = DiGraphMap::<&Name, ()>::with_capacity(intra.len(), 0);
    opinions.keys().map(Path::head).for_each(|head| _ = graph.add_node(head));
    let (intra_orders, cyclic): (HashMap<_, _>, Vec<_>) = graph.nodes().map(|head| intra_order(head, &intra[head], &opinions).map(|order| (head, order)).ok_or(head)).partition_result();
    graph.extend(cyclic.into_iter().map(|head| (head, head, ())));
    graph.extend(opinions.values().flat_map(|opinion| {
        let (head, defined) = (opinion.path.head(), &intra);
        targets(opinion).map(Path::head).filter(move |&target| head != target && defined.contains_key(target)).map(move |target| (head, target, ()))
    }));
    let components = kosaraju_scc(&graph);
    let acyclic = |members: &&Vec<_>| matches!(members, [head] if !graph.contains_edge(*head, *head));
    let cycles = components.iter().filter(|members| !acyclic(members)).flatten().map(|&head| IfcError::Cycle { head: (head).clone() });
    let mut heads = opinions
        .values()
        .flat_map(targets)
        .filter(|target| target.0.len().get() == 1 && !intra.contains_key(target.head()))
        .unique_by(|target| target.head())
        .map(|target| (target.head().clone(), Arc::new(Composed { path: target.clone(), attributes: IndexMap::new(), children: IndexMap::new() })))
        .collect::<IndexMap<_, _>>();
    let mut failures = iter::chain(refused, cycles).collect::<Vec<_>>();
    components.iter().filter(acyclic).flatten().for_each(|&head| {
        let path = Path(NEVec::new(head.clone()));
        let base = Arc::new(Composed { path, attributes: IndexMap::new(), children: IndexMap::new() });
        match graph.neighbors(head).all(|dependency| heads.contains_key(dependency)).then(|| occurrence(head, &intra_orders[head], base, &heads, &opinions, &stated)) {
            Some(Ok(node)) => drop(heads.insert(head.clone(), node)),
            Some(Err(errors)) => failures.extend(errors),
            None => {}
        }
    });
    heads.retain(|head, _| intra.contains_key(head));
    (Model::new(schemas, heads, &graph), failures)
}
