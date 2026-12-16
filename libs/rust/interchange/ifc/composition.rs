use core::{iter, mem};
use std::sync::Arc;

use hashbrown::HashMap;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use petgraph::Direction;
use petgraph::algo::kosaraju_scc;
use petgraph::graphmap::DiGraphMap;
use validated::Validated;

use crate::{Composed, Header, IfcError, Layer, Model, Name, Node, Path, descend, distinct, schemas};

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
    let header = layers.first().header.clone();
    let (schemas, data): (Vec<_>, Vec<_>) = layers.into_iter().rev().map(|Layer { schemas, data, .. }| (schemas, data)).unzip();
    Layer { header, imports: Vec::new(), schemas: schemas.into_iter().flatten().collect(), data: flatten(data.into_iter().flatten()).into_values().collect() }
}

#[must_use]
pub fn opinions(layers: &NEVec<Layer>) -> IndexMap<(&Path, Subject<&Name, &str>), NEVec<(&Header, Option<Either<&Path, &serde_json::Value>>)>> {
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
        .fold(IndexMap::<_, NEVec<_>>::new(), |mut held, (key, opinion)| {
            held.entry(key).and_modify(|stated| stated.push(opinion)).or_insert_with(|| NEVec::new(opinion));
            held
        })
}

pub fn conflicts(layers: &NEVec<Layer>) -> impl Iterator<Item = ((&Path, Subject<&Name, &str>), NEVec<(&Header, Option<Either<&Path, &serde_json::Value>>)>)> {
    opinions(layers).into_iter().filter(|(_, stated)| stated.iter().any(|(_, opinion)| *opinion != stated.first().1))
}

#[must_use]
pub(crate) fn flatten<V, I>(nodes: I) -> IndexMap<Path, Node<V>>
where I: IntoIterator<Item = Node<V>> {
    nodes.into_iter().fold(IndexMap::new(), |mut held, Node { path, children, inherits, attributes }| {
        let opinions = held.entry(path).or_insert_with_key(|path| Node::new(path.clone()));
        opinions.children.extend(children);
        inherits.into_iter().for_each(|(name, target)| {
            let present = target.is_some();
            let (index, previous) = opinions.inherits.insert_full(name, target);
            if !present || previous.flatten().is_none() {
                opinions.inherits.move_index(index, opinions.inherits.len() - 1);
            }
        });
        opinions.attributes.extend(attributes);
        held
    })
}

pub(crate) fn transcoded<V, U>(nodes: impl IntoIterator<Item = (Path, Node<V>)>, value: impl Fn(&Path, &str, V) -> Result<U, IfcError>) -> (IndexMap<Path, Node<U>>, Vec<IfcError>) {
    let (held, refused): (IndexMap<_, _>, Vec<Vec<_>>) = nodes
        .into_iter()
        .map(|(key, Node { path, children, inherits, attributes })| {
            let (attributes, failures): (IndexMap<_, _>, Vec<_>) =
                attributes.into_iter().map(|(id, opinion)| opinion.map(|stated| value(&path, &id, stated)).transpose().map(|opinion| (id, opinion))).partition_result();
            ((key, Node { path, children, inherits, attributes }), failures)
        })
        .unzip();
    (held, refused.into_iter().flatten().collect())
}

// --- [COMPOSITION]

pub fn compose(layers: NEVec<Layer>) -> Result<Model, NEVec<IfcError>> {
    let (model, failures) = compose_partial(layers);
    NEVec::try_from_vec(failures).map_or(Ok(model), Err)
}

#[must_use]
pub fn compose_partial(layers: NEVec<Layer>) -> (Model, Vec<IfcError>) {
    fn resolved(head: &Name, root: &Arc<Composed>, heads: &IndexMap<Name, Arc<Composed>>, target: &Path) -> Result<Arc<Composed>, IfcError> {
        let (_, names) = target.0.split_first();
        let found = if target.head() == head { names.iter().try_fold(root, |node, name| node.children.get(name)) } else { descend(heads, target) };
        match (found, names) {
            (Some(node), _) => Ok(node.clone()),
            (None, []) => Ok(Arc::new(Composed { path: target.clone(), attributes: IndexMap::new(), children: IndexMap::new() })),
            (None, _) => Err(IfcError::Missing { path: target.clone() }),
        }
    }
    fn descend_mut<'node>(root: &'node mut Arc<Composed>, target: &Path) -> Option<&'node mut Arc<Composed>> {
        let (_, names) = target.0.split_first();
        names.iter().try_fold(root, |node, name| Arc::make_mut(node).children.get_mut(name))
    }
    let Layer { schemas, data, .. } = federate(layers);
    let decode = schemas::decoder(schemas.iter().map(|(id, schema)| (&**id, schema)));
    let (opinions, refused) = transcoded(data.into_iter().map(|node| (node.path.clone(), node)), move |path, id, value: serde_json::Value| decode(path, id, &value).map(Arc::new));
    let stated = opinions
        .keys()
        .flat_map(|path| iter::successors(path.0.iter().as_slice().split_last(), |&(_, parent)| parent.split_last()).filter(|(_, parent)| !parent.is_empty()))
        .map(|(name, parent)| (parent, name))
        .into_grouping_map()
        .collect::<IndexSet<_>>();
    let absent = (IndexMap::new(), IndexMap::new(), IndexMap::new());
    let occurrence = |head: &Name, order: &[Path], root: Arc<Composed>, heads: &IndexMap<Name, Arc<Composed>>| {
        let (root, failures) = order
            .iter()
            .map(|current| (current, opinions.get(current.0.iter().as_slice()), stated.get(current.0.iter().as_slice())))
            .filter(|&(_, opinion, below)| opinion.is_some() || below.is_some())
            .fold((root, Vec::new()), |(mut root, mut failures), (current, opinion, below)| {
                let (inherited, listed, written) = opinion.map_or((&absent.0, &absent.1, &absent.2), |opinion| (&opinion.inherits, &opinion.children, &opinion.attributes));
                let resolve = |target: &Path| resolved(head, &root, heads, target);
                let kept_attribute = |id: &str| written.get(id).is_none_or(Option::is_some);
                let kept_child = |name: &Name| listed.get(name).is_none_or(Option::is_some);
                let resolution = inherited
                    .values()
                    .flatten()
                    .map(resolve)
                    .collect::<Validated<Vec<_>, _>>()
                    .map2(
                        listed
                            .iter()
                            .filter_map(|(name, target)| Some(name).zip(target.as_ref()))
                            .map(|(name, target)| Ok::<_, IfcError>((name.clone(), resolve(target)?)))
                            .collect::<Validated<Vec<_>, _>>(),
                        |sources, parents| (sources, parents),
                    )
                    .ok();
                let (mut node, sources, parents, unresolved) = match resolution {
                    Ok((sources, parents)) => (descend_mut(&mut root, current).map(Arc::make_mut), sources, parents, Vec::new()),
                    Err(errors) => (None, Vec::new(), Vec::new(), Vec::from(errors)),
                };
                let children = iter::chain(
                    node.as_deref_mut().map_or_default(|node| mem::take(&mut node.children)),
                    sources.iter().flat_map(|source| &source.children).map(|(name, child)| (name.clone(), child.clone())),
                )
                .filter(|(name, _)| kept_child(name))
                .chain(parents)
                .collect::<IndexMap<_, _>>();
                let attributes = iter::chain(
                    node.as_deref_mut().map_or_default(|node| mem::take(&mut node.attributes)),
                    sources.iter().flat_map(|source| &source.attributes).chain(written.iter().filter_map(|(id, value)| Some(id).zip(value.as_ref()))).map(|(id, value)| (id.clone(), value.clone())),
                )
                .filter(|(id, _)| kept_attribute(id))
                .collect::<IndexMap<_, _>>();
                failures.extend(iter::chain(
                    unresolved,
                    node.as_ref()
                        .and(below)
                        .into_iter()
                        .flatten()
                        .filter(|&&name| !children.contains_key(name) && !listed.contains_key(name))
                        .map(|&name| IfcError::Missing { path: current.child(name.clone()) }),
                ));
                iter::zip(node, [(attributes, children)]).for_each(|(node, (attributes, children))| (node.attributes, node.children) = (attributes, children));
                (root, failures)
            });
        NEVec::try_from_vec(failures).map_or(Ok(root), Err)
    };
    let mut graph = opinions.keys().map(Path::head).fold(DiGraphMap::<&Name, ()>::new(), |mut graph, head| {
        graph.add_node(head);
        graph
    });
    let intra = opinions.keys().map(|path| (path.head(), path)).into_group_map();
    let intra_order = |head: &Name, head_paths: &[&Path]| -> Option<Vec<Path>> {
        let prefixes = |target: &Path| {
            let (first, rest) = target.0.split_first();
            let head_path = Path(NEVec::new(first.clone()));
            iter::once(head_path.clone())
                .chain(rest.iter().scan(head_path, |acc, name| {
                    *acc = acc.child(name.clone());
                    Some(acc.clone())
                }))
                .collect::<Vec<_>>()
        };
        let references = head_paths
            .iter()
            .copied()
            .flat_map(|path| {
                opinions
                    .get(path)
                    .into_iter()
                    .flat_map(|opinion| opinion.inherits.values().chain(opinion.children.values()).flatten())
                    .filter(|target| target.head() == head)
                    .map(move |target| (path, target))
            })
            .collect::<Vec<_>>();
        let nodes = iter::once(Path(NEVec::new(head.clone()))).chain(head_paths.iter().copied().chain(references.iter().map(|(_, target)| *target)).flat_map(prefixes)).collect::<IndexSet<_>>();
        let parents = nodes.iter().filter_map(|child| {
            let (_, prefix) = child.0.iter().as_slice().split_last()?;
            nodes.get(prefix).map(|parent| (child, parent))
        });
        let dependencies = references.into_iter().flat_map(|(from, target)| {
            let descendants = head_paths.iter().copied().filter(move |path| path.0.iter().as_slice().starts_with(target.0.iter().as_slice()));
            iter::once(target).chain(descendants).map(move |target| (from, target))
        });
        let local = parents.chain(dependencies).fold(
            nodes.iter().fold(DiGraphMap::<&Path, ()>::new(), |mut local, path| {
                local.add_node(path);
                local
            }),
            |mut local, (from, target)| {
                local.add_edge(from, target, ());
                local
            },
        );
        let components = kosaraju_scc(&local);
        components.iter().all(|members| matches!(members, [only] if !local.contains_edge(*only, *only))).then(|| components.into_iter().flatten().cloned().collect())
    };
    let (intra_orders, cyclic): (HashMap<_, _>, Vec<_>) =
        graph.nodes().map(|head| intra_order(head, intra.get(head).map_or_default(Vec::as_slice)).map(|order| (head, order)).ok_or(head)).partition_result();
    graph.extend(cyclic.into_iter().map(|head| (head, head, ())));
    let crossing = opinions
        .iter()
        .flat_map(|(path, opinion)| opinion.inherits.values().chain(opinion.children.values()).flatten().filter(|target| path.head() != target.head()).map(|target| (path.head(), target.head(), ())))
        .filter(|&(_, target, ())| graph.contains_node(target))
        .collect::<Vec<_>>();
    graph.extend(crossing);
    let components = kosaraju_scc(&graph);
    let acyclic = |members: &&Vec<_>| matches!(members, [head] if !graph.contains_edge(*head, *head));
    let cycles = components.iter().filter(|members| !acyclic(members)).flatten().map(|&head| IfcError::Cycle { head: (head).clone() });
    let (heads, failures) =
        components.iter().filter(acyclic).flatten().fold((IndexMap::<Name, Arc<Composed>>::new(), iter::chain(refused, cycles).collect::<Vec<_>>()), |(mut heads, mut failures), &head| {
            let path = Path(NEVec::new(head.clone()));
            let base = Arc::new(Composed { path, attributes: IndexMap::new(), children: IndexMap::new() });
            let order = intra_orders.get(head).map_or(&[][..], Vec::as_slice);
            match graph.neighbors(head).all(|dependency| heads.contains_key(dependency)).then(|| occurrence(head, order, base, &heads)) {
                Some(Ok(node)) => drop(heads.insert(head.clone(), node)),
                Some(Err(errors)) => failures.extend(errors),
                None => {}
            }
            (heads, failures)
        });
    let roots = graph.nodes().filter(|&head| graph.neighbors_directed(head, Direction::Incoming).next().is_none()).filter_map(|head| heads.get(head).map(Arc::clone)).collect::<Vec<_>>();
    let nodes = distinct(graph.nodes().filter_map(|head| heads.get(head))).map(Arc::clone).collect::<Vec<_>>();
    let holders = nodes.iter().flat_map(|holder| holder.children.iter().map(move |(name, child)| (child.path.clone(), (name.clone(), holder.clone())))).into_group_map();
    let holding = nodes.iter().flat_map(|node| node.attributes.keys().map(move |id| (id, node))).fold(HashMap::<String, Vec<_>>::new(), |mut held, (id, node)| {
        held.entry_ref(&**id).or_default().push(node.clone());
        held
    });
    (Model { schemas, heads, roots, nodes, holders, holding }, failures)
}
