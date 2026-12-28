use std::iter;

use itertools::Itertools as _;
use xmp_writer::{Namespace, RdfCollectionType};
use xot::{Node, Xot};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub enum Step<'name> {
    Field((&'name str, &'name str)),
    Item(usize),
    Qualifier((&'name str, &'name str)),
}

#[derive(derive_more::Debug, Clone, Copy)]
pub struct Value<'xml> {
    #[debug(skip)]
    pub(super) tree: &'xml Xot,
    pub(super) node: Node,
}

impl<'xml> Value<'xml> {
    #[must_use]
    pub fn literal(self) -> Option<&'xml str> {
        let base = self.base();
        match base.tree.attribute_node(base.node) {
            Some(attribute) => Some(attribute.value()),
            None => (base.attribute("resource").is_none() && base.attribute("parseType").is_none() && base.structure().is_none()).then(|| base.tree.text_content_str(base.node)).flatten(),
        }
    }

    #[must_use]
    pub fn uri(self) -> Option<&'xml str> { self.base().attribute("resource") }

    pub(super) fn array_node(self) -> Option<(RdfCollectionType, Node)> {
        let base = self.base();
        let node = base.element_children().exactly_one().ok()?;
        [RdfCollectionType::Seq, RdfCollectionType::Bag, RdfCollectionType::Alt]
            .into_iter()
            .find(|kind| base.name(node) == (Namespace::Rdf.url(), kind.rdf_type()))
            .map(|kind| (kind, node))
    }

    pub fn array(self) -> Option<(RdfCollectionType, impl Iterator<Item = Self> + use<'xml>)> {
        let (kind, node) = self.array_node()?;
        Some((kind, self.items(node)))
    }

    pub(super) fn items(self, node: Node) -> impl Iterator<Item = Self> + use<'xml> {
        self.tree.children(node).filter(move |&node| self.name(node) == (Namespace::Rdf.url(), "li")).map(move |node| Self { node, ..self })
    }

    pub fn fields(self) -> impl Iterator<Item = ((&'xml str, &'xml str), Self)> {
        let base = self.base();
        base.structure().into_iter().flat_map(move |node| Self { node, ..base }.named().filter(move |&(name, _)| !syntax(name) && name.0 != base.tree.namespace_str(base.tree.xml_namespace())))
    }

    pub fn qualifiers(self) -> impl Iterator<Item = ((&'xml str, &'xml str), Self)> {
        iter::successors(Some(self), |property| property.qualified().map(|(_, value)| Self { node: value, ..*property }))
            .flat_map(|property| {
                let qualified = property.qualified();
                let own = property.tree.attribute_nodes(property.node).filter(move |&node| {
                    let name = property.name(node);
                    !qualified.is_some_and(|(container, _)| container == property.node)
                        && !syntax(name)
                        && (name.0 == property.tree.namespace_str(property.tree.xml_namespace())
                            || property.attribute("resource").is_some()
                            || name == (Namespace::Rdf.url(), "datatype"))
                });
                let extended = qualified.into_iter().flat_map(move |(container, value)| {
                    Self { node: container, ..property }.named()
                        .filter(move |&(name, qualifier)| !syntax(name) && qualifier.node != value)
                        .map(|(_, qualifier)| qualifier.node)
                });
                own.chain(extended).map(move |node| (property.name(node), Self { node, ..property }))
            })
    }

    #[must_use]
    pub fn at(self, path: &[Step<'_>]) -> Option<Self> { path.iter().try_fold(self, |value, &step| value.select(step)) }

    pub(super) fn select(self, step: Step<'_>) -> Option<Self> {
        match step {
            Step::Field(name) => self.fields().filter_map(|(field, value)| (field == name).then_some(value)).exactly_one().ok(),
            Step::Item(index) => self.array().and_then(|(_, mut items)| items.nth(index)),
            Step::Qualifier(name) => self.qualifiers().filter_map(|(qualifier, value)| (qualifier == name).then_some(value)).exactly_one().ok(),
        }
    }

    pub(super) fn base(self) -> Self {
        iter::successors(Some(self), |property| property.qualified().map(|(_, node)| Self { node, ..*property })).last().unwrap_or(self)
    }

    fn qualified(self) -> Option<(Node, Node)> {
        let container = self.description().unwrap_or(self.node);
        let value = Self { node: container, ..self }.named().filter_map(|(name, value)| (name == (Namespace::Rdf.url(), "value")).then_some(value.node)).exactly_one().ok()?;
        Some((container, value))
    }

    fn structure(self) -> Option<Node> {
        self.description().or_else(|| (self.attribute("parseType") == Some("Resource")
            || (self.attribute("resource").is_none() && self.tree.text_content_str(self.node) == Some("")
                && self.tree.attribute_nodes(self.node).any(|node| {
                    let name = self.name(node);
                    !syntax(name) && name.0 != self.tree.namespace_str(self.tree.xml_namespace()) && name != (Namespace::Rdf.url(), "datatype")
                }))).then_some(self.node))
    }

    fn description(self) -> Option<Node> {
        self.element_children().exactly_one().ok().filter(|_| self.attribute("parseType").is_none()).filter(|&node| {
            let (namespace, local) = self.name(node);
            (namespace, local) == (Namespace::Rdf.url(), "Description") || namespace != Namespace::Rdf.url()
        }).filter(|_| self.tree.children(self.node).filter_map(|node| self.tree.text_str(node)).all(|text| text.trim().is_empty()))
    }

    fn element_children(self) -> impl Iterator<Item = Node> {
        self.tree.children(self.node).filter(move |&node| self.tree.is_element(node))
    }

    fn named(self) -> impl Iterator<Item = ((&'xml str, &'xml str), Self)> {
        self.tree.attribute_nodes(self.node).chain(self.element_children()).map(move |node| (self.name(node), Self { node, ..self }))
    }

    fn name(self, node: Node) -> (&'xml str, &'xml str) {
        self.tree.node_name(node).map_or(("", ""), |name| {
            let (local, namespace) = self.tree.name_ns_str(name);
            (namespace, local)
        })
    }

    fn attribute(self, local: &str) -> Option<&'xml str> {
        let namespace = self.tree.namespace(Namespace::Rdf.url())?;
        let name = self.tree.name_ns(local, namespace)?;
        self.tree.get_attribute(self.node, name)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn syntax((namespace, local): (&str, &str)) -> bool {
    namespace == Namespace::Rdf.url() && matches!(local, "about" | "nodeID" | "ID" | "parseType" | "resource" | "value")
}
