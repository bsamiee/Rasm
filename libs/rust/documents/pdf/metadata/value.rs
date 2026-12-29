use core::iter;

use itertools::Itertools as _;
use xmp_writer::{Namespace, RdfCollectionType};
use xot::{Node, Xot};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub enum Step<'name> {
    Field((&'name str, &'name str)),
    Item(usize),
    Language(&'name str),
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
    pub fn literal(self) -> Option<&'xml str> { self.literal_node().map(|(_, text)| text) }

    pub(super) fn literal_node(self) -> Option<(Node, &'xml str)> {
        let base = self.base();
        let text = match base.tree.attribute_node(base.node) {
            Some(attribute) => Some(attribute.value()),
            None => base.tree.text_content_str(base.node).filter(|_| base.attribute("resource").is_none() && base.structure().is_none() && base.attribute("parseType").is_none()),
        }?;
        Some((base.node, text))
    }

    #[must_use]
    pub fn uri(self) -> Option<&'xml str> { self.base().attribute("resource") }

    #[must_use]
    pub fn language(self) -> Option<&'xml str> {
        let name = (self.tree.namespace_str(self.tree.xml_namespace()), "lang");
        self.select(Step::Qualifier(name))?.literal()
    }

    // --- [COLLECTIONS_AND_QUALIFIERS]

    #[must_use]
    pub fn array(self) -> Option<(RdfCollectionType, impl Iterator<Item = Self>)> {
        let (kind, node) = self.array_node()?;
        Some((kind, self.items(node)))
    }

    pub fn fields(self) -> impl Iterator<Item = ((&'xml str, &'xml str), Self)> {
        let base = self.base();
        base.structure().into_iter().flat_map(Self::named).filter(move |&(name, _)| !syntax(name) && name.0 != base.tree.namespace_str(base.tree.xml_namespace()))
    }

    pub fn qualifiers(self) -> impl Iterator<Item = ((&'xml str, &'xml str), Self)> {
        self.chain().flat_map(|(property, qualified)| {
            let own = property.attributes().filter(move |&(name, _)| {
                !qualified.is_some_and(|(container, _)| container.node == property.node)
                    && !syntax(name)
                    && (name.0 == property.tree.namespace_str(property.tree.xml_namespace()) || property.attribute("resource").is_some() || name == (Namespace::Rdf.url(), "datatype"))
            });
            own.chain(qualified.into_iter().flat_map(|(container, value)| container.named().filter(move |&(name, qualifier)| !syntax(name) && qualifier.node != value.node)))
        })
    }

    pub(super) fn alternatives(self) -> impl Iterator<Item = Self> { self.array().into_iter().filter_map(|(kind, items)| matches!(kind, RdfCollectionType::Alt).then_some(items)).flatten() }

    pub(super) fn array_node(self) -> Option<(RdfCollectionType, Node)> {
        let child = self.base().elements().exactly_one().ok()?;
        let name = child.name()?;
        [RdfCollectionType::Seq, RdfCollectionType::Bag, RdfCollectionType::Alt].into_iter().find(|kind| name == (Namespace::Rdf.url(), kind.rdf_type())).map(|kind| (kind, child.node))
    }

    pub(super) fn items(self, node: Node) -> impl Iterator<Item = Self> { Self { node, ..self }.elements().filter(|item| item.name() == Some((Namespace::Rdf.url(), "li"))) }

    // --- [PATHS]

    #[must_use]
    pub fn at(self, path: &[Step<'_>]) -> Option<Self> { path.iter().try_fold(self, |value, &step| value.select(step)) }

    fn select(self, step: Step<'_>) -> Option<Self> {
        match step {
            Step::Field(name) => self.fields().filter_map(|(field, value)| (field == name).then_some(value)).exactly_one().ok(),
            Step::Item(index) => self.array()?.1.nth(index),
            Step::Language(language) => self.translations(language).exactly_one().ok(),
            Step::Qualifier(name) => self.qualifiers().filter_map(|(qualifier, value)| (qualifier == name).then_some(value)).exactly_one().ok(),
        }
    }

    pub(super) fn translations(self, language: &str) -> impl Iterator<Item = Self> { self.alternatives().filter(move |item| item.language().is_some_and(|label| label.eq_ignore_ascii_case(language))) }

    // --- [RDF_STRUCTURE]

    pub(super) fn base(self) -> Self { self.chain().last().map_or(self, |(value, _)| value) }

    fn chain(self) -> impl Iterator<Item = (Self, Option<(Self, Self)>)> { iter::successors(Some((self, self.qualified())), |&(_, target)| target.map(|(_, value)| (value, value.qualified()))) }

    fn qualified(self) -> Option<(Self, Self)> {
        let name = self.tree.name_ns("value", self.tree.namespace(Namespace::Rdf.url())?)?;
        let container = self.description().unwrap_or(self);
        let members = self.tree.attribute_nodes(container.node).chain(self.tree.children(container.node));
        let node = members.filter(|&node| self.tree.node_name(node) == Some(name)).exactly_one().ok()?;
        Some((container, Self { node, ..self }))
    }

    fn structure(self) -> Option<Self> {
        self.description().or_else(|| {
            (self.attribute("parseType") == Some("Resource")
                || (self.attribute("resource").is_none()
                    && self.tree.text_content_str(self.node) == Some("")
                    && self.attributes().any(|(name, _)| !syntax(name) && name.0 != self.tree.namespace_str(self.tree.xml_namespace()) && name != (Namespace::Rdf.url(), "datatype"))))
            .then_some(self)
        })
    }

    fn description(self) -> Option<Self> {
        self.elements()
            .exactly_one()
            .ok()
            .filter(|_| self.attribute("parseType").is_none())
            .filter(|child| child.name().is_some_and(|(namespace, local)| namespace != Namespace::Rdf.url() || local == "Description"))
            .filter(|_| self.tree.children(self.node).filter_map(|node| self.tree.text_str(node)).all(|text| text.trim().is_empty()))
    }

    // --- [XML_NODES]

    fn elements(self) -> impl Iterator<Item = Self> { self.tree.children(self.node).filter(move |&node| self.tree.is_element(node)).map(move |node| Self { node, ..self }) }

    fn named(self) -> impl Iterator<Item = ((&'xml str, &'xml str), Self)> { self.attributes().chain(self.elements().filter_map(|value| Some((value.name()?, value)))) }

    fn attributes(self) -> impl Iterator<Item = ((&'xml str, &'xml str), Self)> {
        self.tree.attribute_nodes(self.node).filter_map(move |node| {
            let value = Self { node, ..self };
            Some((value.name()?, value))
        })
    }

    fn name(self) -> Option<(&'xml str, &'xml str)> {
        let (local, namespace) = self.tree.name_ns_str(self.tree.node_name(self.node)?);
        Some((namespace, local))
    }

    fn attribute(self, local: &str) -> Option<&'xml str> {
        let namespace = self.tree.namespace(Namespace::Rdf.url())?;
        self.tree.get_attribute(self.node, self.tree.name_ns(local, namespace)?)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn syntax((namespace, local): (&str, &str)) -> bool { namespace == Namespace::Rdf.url() && matches!(local, "about" | "nodeID" | "ID" | "parseType" | "resource" | "value") }
