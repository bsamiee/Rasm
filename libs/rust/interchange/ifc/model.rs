use core::hash::Hash;
use core::{iter, mem, ptr};
use std::collections::HashSet;
use std::sync::Arc;

use hashbrown::HashMap;
use indexmap::IndexMap;
use itertools::Itertools as _;
use petgraph::Direction;
use petgraph::graphmap::DiGraphMap;

use crate::schemas::Schema;
use crate::{IfcError, Name, Path, Value};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Composed {
    pub path: Path,
    pub attributes: IndexMap<Box<str>, Arc<Value>>,
    pub children: IndexMap<Name, Arc<Self>>,
}

impl PartialEq for Composed {
    fn eq<'node>(&'node self, other: &'node Self) -> bool { equivalent([(self, Some(other))]) }
}

impl Drop for Composed {
    fn drop(&mut self) {
        let mut pending = mem::take(&mut self.children).into_values().collect::<Vec<_>>();
        iter::from_fn(|| {
            let child = Arc::into_inner(pending.pop()?);
            pending.extend(child.into_iter().flat_map(|mut child| mem::take(&mut child.children).into_values()));
            Some(())
        })
        .for_each(drop)
    }
}

#[derive(Debug, Clone)]
pub struct Model {
    pub mut(self) schemas: IndexMap<Box<str>, Schema>,
    pub(crate) heads: IndexMap<Name, Arc<Composed>>,
    roots: Vec<usize>,
    nodes: Vec<Arc<Composed>>,

    holders: HashMap<Path, Vec<(usize, usize)>>,
    incoming: Vec<Vec<(usize, usize)>>,
    holding: HashMap<Box<str>, Vec<usize>>,
}

impl Model {
    pub(crate) fn new(schemas: IndexMap<Box<str>, Schema>, heads: IndexMap<Name, Arc<Composed>>, graph: &DiGraphMap<&Name, ()>) -> Self {
        let nodes = reached(graph.nodes().filter_map(|head| heads.get(head)), Arc::as_ptr, |node| node.children.values()).cloned().collect::<Vec<_>>();
        let indices = nodes.iter().enumerate().map(|(index, node)| (Arc::as_ptr(node), index)).collect::<HashMap<_, _>>();
        let roots = graph
            .nodes()
            .filter(|&head| !graph.neighbors_directed(head, Direction::Incoming).any(|parent| heads.contains_key(parent)))
            .filter_map(|head| heads.get(head))
            .map(|node| indices[&Arc::as_ptr(node)])
            .collect();

        let mut holders = HashMap::<Path, Vec<_>>::new();
        let mut incoming = vec![Vec::new(); nodes.len()];
        let mut holding = HashMap::<Box<str>, Vec<_>>::new();
        nodes.iter().enumerate().for_each(|(parent, node)| {
            node.children.values().enumerate().for_each(|(slot, child)| {
                let index = indices[&Arc::as_ptr(child)];
                holders.entry_ref(&child.path).or_default().push((parent, index));
                incoming[index].push((parent, slot));
            });
            node.attributes.keys().for_each(|id| holding.entry_ref(id).or_default().push(parent));
        });
        Self { schemas, heads, roots, nodes, holders, incoming, holding }
    }

    pub fn roots(&self) -> impl ExactSizeIterator<Item = &Composed> { self.roots.iter().map(|&index| self.nodes[index].as_ref()) }

    pub fn nodes(&self) -> impl ExactSizeIterator<Item = &Composed> { self.nodes.iter().map(Arc::as_ref) }

    pub fn head(&self, name: &str) -> Option<&Composed> { self.heads.get(name).map(Arc::as_ref) }

    pub fn get(&self, path: &Path) -> Result<&Composed, IfcError> { self.at(path).map(Arc::as_ref).ok_or_else(|| IfcError::Missing { path: path.clone() }) }

    pub(crate) fn at(&self, path: &Path) -> Option<&Arc<Composed>> {
        let (head, names) = path.0.split_first();
        descend(self.heads.get(head)?, names)
    }

    // --- [ATTRIBUTES]

    pub fn holding<'model>(&'model self, id: &str) -> impl Iterator<Item = &'model Composed> + use<'model> { self.holding.get(id).into_iter().flatten().map(|&index| self.nodes[index].as_ref()) }

    pub(crate) fn attributed<'model, 'id, T, I>(&'model self, attributes: I) -> impl Iterator<Item = (&'model Composed, T, &'model Value)> + use<'model, T, I>
    where
        T: Copy,
        I: IntoIterator<Item = (&'id str, T)>,
    {
        attributes
            .into_iter()
            .enumerate()
            .filter_map(|(priority, (id, tag))| {
                let (id, holders) = self.holding.get_key_value(id)?;
                Some(holders.iter().map(move |&index| ((index, priority), id, tag)))
            })
            .kmerge_by(|(left, ..), (right, ..)| left < right)
            .map(|((index, _), id, tag)| {
                let node = self.nodes[index].as_ref();
                (node, tag, node.attributes[id].as_ref())
            })
    }

    // --- [OCCURRENCES]

    pub fn parents<'model>(&'model self, path: &Path) -> impl Iterator<Item = &'model Composed> + Clone + use<'model> {
        let (head, names) = path.0.split_first();
        let direct = names.split_last().and_then(|(leaf, ancestors)| {
            let node = descend(self.heads.get(head)?, ancestors)?;
            node.children.contains_key(leaf).then(|| node.as_ref())
        });
        iter::chain(direct, self.holders.get(path).into_iter().flatten().map(|&(parent, _)| self.nodes[parent].as_ref()))
    }

    pub fn ancestors<'model>(&'model self, path: &Path) -> impl Iterator<Item = &'model Composed> + use<'model> {
        reached(self.holders.get(path).into_iter().flatten().map(|&(parent, _)| parent), |index| index, move |index| self.incoming[index].iter().map(|&(parent, _)| parent))
            .map(|index| self.nodes[index].as_ref())
            .chain((path.0.len().get() > 1).then(|| self.lineage(path)).flatten().into_iter().flat_map(|(_, ancestors)| ancestors.into_iter().rev()))
    }

    pub(crate) fn lineage<'model>(&'model self, path: &Path) -> Option<(&'model Composed, Vec<&'model Composed>)> {
        let (head, names) = path.0.split_first();
        let mut ancestors = Vec::with_capacity(names.len());
        let node = names.iter().try_fold(self.head(head)?, |node, name| {
            let child = node.children.get(name)?;
            ancestors.push(node);
            Some(child.as_ref())
        })?;
        Some((node, ancestors))
    }

    #[must_use]
    pub fn occurrences(&self, path: &Path) -> Vec<Path> {
        let parents = |index: usize| self.incoming[index].iter().filter_map(|&(parent, slot)| self.nodes[parent].children.get_index(slot).map(|(name, _)| (name, parent)));
        let rooted = |&index: &usize, names: &[&Name]| self.incoming[index].is_empty().then(|| self.nodes[index].path.join(names.iter().rev().copied()));
        match self.holders.get(path) {
            None => self.at(path).map(|_| path.clone()).into_iter().collect(),
            Some(holders) => holders.iter().map(|&(_, index)| index).unique().flat_map(|index| walk(index, &parents, rooted)).flatten().collect(),
        }
    }
}

impl PartialEq for Model {
    fn eq(&self, other: &Self) -> bool {
        self.schemas == other.schemas
            && self.holders == other.holders
            && self.incoming == other.incoming
            && self.holding == other.holding
            && self.heads.len() == other.heads.len()
            && self.roots.len() == other.roots.len()
            && self.nodes.len() == other.nodes.len()
            && equivalent(
                self.heads
                    .iter()
                    .map(|(name, left)| (left.as_ref(), other.head(name)))
                    .chain(self.roots().zip(other.roots()).chain(self.nodes().zip(other.nodes())).map(|(left, right)| (left, Some(right)))),
            )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EQUALITY]

fn equivalent<'node>(starts: impl IntoIterator<Item = (&'node Composed, Option<&'node Composed>)>) -> bool {
    reached(
        starts,
        |(left, right)| (ptr::from_ref(left), right.map(ptr::from_ref)),
        |(left, right)| left.children.iter().map(move |(name, child)| (child.as_ref(), right.and_then(|right| right.children.get(name)).map(Arc::as_ref))),
    )
    .all(|(left, right)| right.is_some_and(|right| left.path == right.path && left.attributes == right.attributes && left.children.len() == right.children.len()))
}

// --- [TRAVERSAL]

pub(crate) fn descend<'nodes>(root: &'nodes Arc<Composed>, names: &[Name]) -> Option<&'nodes Arc<Composed>> { names.iter().try_fold(root, |node, name| node.children.get(name)) }

pub(crate) fn reached<T, K, I>(starts: impl IntoIterator<Item = T>, key: impl Fn(T) -> K, next: impl Fn(T) -> I) -> impl Iterator<Item = T>
where
    T: Copy,
    K: Hash + Eq,
    I: IntoIterator<Item = T>,
{
    let mut pending = starts.into_iter().collect::<Vec<_>>();
    let mut seen = HashSet::new();
    let mut deferred = None;
    iter::from_fn(move || {
        pending.extend(deferred.take().into_iter().flat_map(&next));
        iter::from_fn(|| pending.pop()).find(|&node| seen.insert(key(node))).inspect(|&node| _ = deferred.insert(node))
    })
}

pub(crate) fn walk<'name, T, U, I>(root: T, edges: impl Fn(T) -> I, mut visit: impl FnMut(&T, &[&'name Name]) -> U) -> impl Iterator<Item = U>
where I: Iterator<Item = (&'name Name, T)> {
    let first = visit(&root, &[]);
    let mut pending = vec![edges(root)];
    let mut path = Vec::new();
    iter::once(first).chain(iter::from_fn(move || {
        let (name, node) = iter::from_fn(|| {
            Some(pending.last_mut()?.next().or_else(|| {
                pending.pop();
                path.pop();
                None
            }))
        })
        .flatten()
        .next()?;
        path.push(name);
        let found = visit(&node, &path);
        pending.push(edges(node));
        Some(found)
    }))
}
