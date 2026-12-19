use core::hash::Hash;
use core::{mem, ptr};
use std::collections::HashSet;
use std::sync::Arc;

use hashbrown::HashMap;
use indexmap::IndexMap;
use nonempty_collections::NonEmptyIterator as _;
use petgraph::Direction;
use petgraph::graphmap::DiGraphMap;

use crate::schemas::Schema;
use crate::{IfcError, Name, Path, Value};

#[derive(Debug, Clone)]
pub struct Composed {
    pub path: Path,
    pub attributes: IndexMap<Box<str>, Arc<Value>>,
    pub children: IndexMap<Name, Arc<Self>>,
}

impl PartialEq for Composed {
    fn eq<'node>(&'node self, other: &'node Self) -> bool {
        let matched = |(left, right): (&Self, Option<&Self>)| right.is_some_and(|right| left.path == right.path && left.attributes == right.attributes && left.children.len() == right.children.len());
        let next = move |(left, right): (&'node Self, Option<&'node Self>)| {
            left.children
                .iter()
                .map(move |(name, child)| (child.as_ref(), right.and_then(|right| right.children.get(name)).map(Arc::as_ref)))
                .filter(move |&pair @ (child, _)| !child.children.is_empty() || !matched(pair))
        };
        matched((self, Some(other))) && reached(next((self, Some(other))), |(left, right)| (ptr::from_ref(left), right.map(ptr::NonNull::from)), next).all(matched)
    }
}

impl Drop for Composed {
    fn drop(&mut self) {
        let mut pending = mem::take(&mut self.children).into_values().collect::<Vec<_>>();
        core::iter::from_fn(|| {
            let child = Arc::into_inner(pending.pop()?);
            pending.extend(child.into_iter().flat_map(|mut child| mem::take(&mut child.children).into_values()));
            Some(())
        })
        .for_each(drop)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Model {
    pub mut(self) schemas: IndexMap<Box<str>, Schema>,
    pub(crate) heads: IndexMap<Name, Arc<Composed>>,
    pub(crate) roots: Vec<Arc<Composed>>,
    nodes: Vec<Arc<Composed>>,
    holders: HashMap<Path, Vec<(usize, usize)>>,
    holding: HashMap<String, Vec<usize>>,
}

impl Model {
    pub(crate) fn new(schemas: IndexMap<Box<str>, Schema>, heads: IndexMap<Name, Arc<Composed>>, graph: &DiGraphMap<&Name, ()>) -> Self {
        let roots = graph.nodes().filter(|&head| graph.neighbors_directed(head, Direction::Incoming).next().is_none()).filter_map(|head| heads.get(head).cloned()).collect();
        let nodes = distinct(graph.nodes().filter_map(|head| heads.get(head))).cloned().collect::<Vec<_>>();
        let mut holders = HashMap::<Path, Vec<_>>::new();
        let mut holding = HashMap::<String, Vec<_>>::new();
        nodes.iter().enumerate().for_each(|(parent, node)| {
            node.children.values().enumerate().for_each(|(index, child)| {
                holders.entry_ref(&child.path).or_default().push((parent, index));
            });
            node.attributes.keys().for_each(|id| holding.entry_ref(&**id).or_default().push(parent));
        });
        Self { schemas, heads, roots, nodes, holders, holding }
    }

    pub fn roots(&self) -> impl Iterator<Item = &Composed> { self.roots.iter().map(Arc::as_ref) }

    pub fn nodes(&self) -> impl Iterator<Item = &Composed> { self.nodes.iter().map(Arc::as_ref) }

    pub fn head(&self, name: &str) -> Option<&Composed> { self.heads.get(name).map(Arc::as_ref) }

    pub fn get(&self, path: &Path) -> Result<&Composed, IfcError> { descend(&self.heads, path).map(Arc::as_ref).ok_or_else(|| IfcError::Missing { path: path.clone() }) }

    pub fn holding(&self, id: &str) -> impl Iterator<Item = &Composed> { self.holding.get(id).into_iter().flatten().map(|&index| self.nodes[index].as_ref()) }

    pub fn parents(&self, path: &Path) -> impl Iterator<Item = &Composed> + Clone { self.holders.get(path).into_iter().flatten().map(|&(parent, _)| self.nodes[parent].as_ref()) }

    pub fn ancestors<'model>(&'model self, path: &Path) -> impl Iterator<Item = &'model Composed> {
        reached(self.parents(path), |node: &'model Composed| &node.path, move |node: &'model Composed| self.parents(&node.path))
    }

    #[must_use]
    pub fn occurrences(&self, path: &Path) -> Vec<Path> {
        match self.holders.get(path) {
            None => descend(&self.heads, path).map(|_| path.clone()).into_iter().collect(),
            Some(holders) => {
                let at = |parent: usize, index: usize| self.nodes[parent].children[index].as_ref();
                let incoming = |node: &Composed| {
                    let identity = ptr::from_ref(node);
                    self.holders.get(&node.path).into_iter().flatten().rev().filter(move |&&(parent, index)| ptr::eq(at(parent, index), identity)).map(|&(parent, _)| self.nodes[parent].as_ref())
                };
                let reachable = reached(holders.iter().rev().map(|&(parent, index)| at(parent, index)), ptr::from_ref, incoming).collect::<Vec<_>>();
                let relevant = reachable.iter().copied().map(ptr::from_ref).collect::<HashSet<_>>();
                let mut names = Vec::new();
                let mut pending = reachable.into_iter().filter(|node| incoming(node).next().is_none()).rev().map(|node| (node, &node.path, 0, None)).collect::<Vec<_>>();
                core::iter::from_fn(|| {
                    let (node, root, depth, step) = pending.pop()?;
                    names.truncate(depth);
                    names.extend(step);
                    pending.extend(node.children.iter().rev().filter(|(_, child)| relevant.contains(&Arc::as_ptr(child))).map(|(name, child)| (child.as_ref(), root, names.len(), Some(name))));
                    Some((node.path == *path).then(|| Path(root.0.nonempty_iter().chain(names.iter().copied()).cloned().collect())))
                })
                .flatten()
                .collect()
            }
        }
    }
}

pub(crate) fn descend<'nodes>(heads: &'nodes IndexMap<Name, Arc<Composed>>, path: &Path) -> Option<&'nodes Arc<Composed>> {
    let (head, names) = path.0.split_first();
    names.iter().try_fold(heads.get(head)?, |node, name| node.children.get(name))
}

pub(crate) fn reached<T, K, I>(starts: impl IntoIterator<Item = T>, key: impl Fn(T) -> K, next: impl Fn(T) -> I) -> impl Iterator<Item = T>
where
    T: Copy,
    K: Hash + Eq,
    I: IntoIterator<Item = T>,
{
    let mut pending = starts.into_iter().collect::<Vec<_>>();
    let mut seen = HashSet::new();
    let mut deferred = None;
    core::iter::from_fn(move || {
        pending.extend(deferred.take().into_iter().flat_map(&next));
        core::iter::from_fn(|| pending.pop()).find(|&node| seen.insert(key(node))).inspect(|&node| _ = deferred.insert(node))
    })
}

pub(crate) fn distinct<'model>(starts: impl IntoIterator<Item = &'model Arc<Composed>>) -> impl Iterator<Item = &'model Arc<Composed>> { reached(starts, Arc::as_ptr, |node| node.children.values()) }
