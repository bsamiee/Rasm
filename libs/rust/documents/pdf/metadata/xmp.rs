use core::ops::Range;
use std::sync::Arc;

use itertools::Itertools as _;
use xmlparser::XmlCharExt as _;
use xmp_writer::{Array, Element, Namespace, RdfCollectionType, XmpWriter};
use xot::{NameId, NamespaceId, Node, Xot};

use super::value::{Step, Value};
use crate::{PdfError, Refusal};

// --- [VALUES] --------------------------------------------------------------------------

const XMP: &str = "adobe:ns:meta/";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Xmp {
    tree: Xot,
    document: Node,
    rdf: Node,
}

impl Xmp {
    pub fn new(writer: XmpWriter<'_>) -> Result<Self, PdfError> { Self::parse(writer.finish(None).as_bytes()) }

    pub fn parse(bytes: &[u8]) -> Result<Self, PdfError> {
        let mut tree = Xot::new();
        let document = tree.parse(str::from_utf8(bytes)?.trim_start_matches('\u{feff}')).map_err(xot::Error::from)?;
        Ok(Self { rdf: rdf_node(&tree, document)?, tree, document })
    }

    #[must_use]
    pub fn xml(&self) -> (&Xot, Node) { (&self.tree, self.document) }

    pub fn serialize(&self) -> Result<String, PdfError> { Ok(self.tree.to_string(self.document)?) }

    pub fn property(&self, (namespace, local): (&str, &str)) -> impl Iterator<Item = Node> + use<'_> {
        let name = self.tree.namespace(namespace).and_then(|namespace| self.tree.name_ns(local, namespace));
        self.properties(name)
    }

    pub fn values(&self, name: (&str, &str)) -> impl Iterator<Item = Value<'_>> + use<'_> {
        self.property(name).map(|node| Value { tree: &self.tree, node })
    }

    pub fn set_text(&mut self, name: (&str, &str), text: &str) -> Result<(), PdfError> {
        let attribute = self.property(name).exactly_one().ok().filter(|&node| self.tree.is_attribute_node(node));
        match attribute {
            Some(node) => set_literal(&mut self.tree, node, text),
            None => self.edit_property(name, |tree, node| {
                let property = Value { tree, node };
                property.literal().ok_or_else(|| invalid("expected a literal property"))?;
                let target = property.base().node;
                set_literal(tree, target, text)
            }),
        }
    }

    pub fn write<'schema>(&mut self, name: (&str, &str), path: &[Step<'_>], write: impl FnOnce(Element<'_, 'schema>)) -> Result<(), PdfError> {
        let mut writer = XmpWriter::new();
        write(writer.element("value", Namespace::Rdf));
        let packet = writer.finish(None);
        self.edit_property(name, |tree, node| {
            let target = path_value(Value { tree, node }, path)?.base().node;
            let (document, source) = donor(tree, &packet)?;
            replace_value(tree, target, source)?;
            Ok(tree.remove(document)?)
        })
    }

    pub fn splice<'schema>(&mut self, name: (&str, &str), path: &[Step<'_>], range: Range<usize>, write: impl FnOnce(&mut Array<'_, 'schema>)) -> Result<(), PdfError> {
        self.edit_property(name, |tree, node| {
            let value = path_value(Value { tree, node }, path)?;
            let (kind, array) = value.array_node().ok_or_else(|| invalid("expected an RDF array"))?;
            let items = value.items(array).map(|item| item.node).collect::<Vec<_>>();
            let removed = items.get(range.clone()).ok_or_else(|| invalid(&format!("array range {range:?} exceeds {} items", items.len())))?;
            let anchor = items.get(range.end).copied();
            let mut writer = XmpWriter::new();
            write(&mut writer.element("value", Namespace::Rdf).array(kind));
            let (document, source) = donor(tree, &writer.finish(None))?;
            let source = Value { tree, node: source };
            let (_, source_array) = source.array_node().ok_or_else(|| invalid("expected an RDF array"))?;
            let inserted = source.items(source_array).map(|item| item.node).collect::<Vec<_>>();
            removed.iter().try_for_each(|&node| tree.remove(node))?;
            inserted.into_iter().try_for_each(|node| {
                let item = tree.clone_with_prefixes(node);
                match anchor {
                    Some(anchor) => tree.insert_before(anchor, item),
                    None => tree.append(array, item),
                }
            })?;
            Ok(tree.remove(document)?)
        })
    }

    pub fn set_localized(&mut self, name: (&str, &str), (language, text): (&str, &str)) -> Result<(), PdfError> {
        (!language.is_empty() && language.chars().all(|character| character.is_xml_char())).then_some(()).ok_or_else(|| invalid("alt-text language"))?;
        self.edit_property(name, |tree, property| {
            let value = Value { tree, node: property };
            let property = value.base().node;
            let existing = match value.array_node() {
                Some((RdfCollectionType::Alt, node)) => Some(node),
                Some(_) => Err(invalid("expected an rdf:Alt"))?,
                None => None,
            };
            let namespace = tree.add_namespace(Namespace::Rdf.url());
            let alt_name = tree.add_name_ns("Alt", namespace);
            let item_name = tree.add_name_ns("li", namespace);
            let lang_name = tree.add_name_ns("lang", tree.xml_namespace());
            let alt = match existing {
                Some(alt) => alt,
                None => {
                    let literal = tree.text_content_str(property).filter(|_| tree.attributes(property).is_empty()).ok_or_else(|| missing("rdf:Alt"))?.to_owned();
                    let children = tree.children(property).collect::<Vec<_>>();
                    children.into_iter().try_for_each(|node| tree.remove(node))?;
                    let alt = appended(tree, property, alt_name)?;
                    (!literal.is_empty() && !language.eq_ignore_ascii_case("x-default"))
                        .then(|| localized_item(tree, alt, item_name, lang_name, "x-default", &literal))
                        .transpose()?;
                    alt
                }
            };
            let selected = {
                let mut matching = tree.children(alt).filter(|&node| {
                    let language_name = (tree.namespace_str(tree.xml_namespace()), "lang");
                    tree.node_name(node) == Some(item_name)
                        && (Value { tree, node }).select(Step::Qualifier(language_name)).and_then(Value::literal)
                            .is_some_and(|label| label.eq_ignore_ascii_case(language))
                });
                (matching.next(), matching.next())
            };
            match selected {
                (Some(item), None) => {
                    let value = Value { tree, node: item };
                    value.literal().ok_or_else(|| invalid("expected a literal alt-text item"))?;
                    let target = value.base().node;
                    set_literal(tree, target, text)
                },
                (None, None) => localized_item(tree, alt, item_name, lang_name, language, text),
                _ => Err(invalid("multiple alt-text values for one language")),
            }
        })
    }

    pub fn remove(&mut self, (namespace, local): (&str, &str)) -> Result<usize, PdfError> {
        self.remove_properties(|candidate| candidate == (local, namespace))
    }

    pub fn merge(&mut self, writer: XmpWriter<'_>) -> Result<(), PdfError> {
        let mut updated = self.clone();
        let source = updated.tree.parse(&writer.finish(None)).map_err(xot::Error::from)?;
        let rdf = rdf_node(&updated.tree, source)?;
        let description = updated.tree.children(rdf).find(|&node| updated.tree.is_element(node)).ok_or_else(|| missing("rdf:Description"))?;
        let properties = updated.tree.children(description).filter_map(|node| updated.tree.node_name(node).map(|name| (name, node))).collect::<Vec<_>>();
        let destination = updated.description()?;
        properties.into_iter().try_for_each(|(name, value)| {
            let property = updated.tree.clone_with_prefixes(value);
            let replaced = updated.properties(Some(name)).collect::<Vec<_>>();
            match replaced.as_slice() {
                [node] if updated.tree.is_element(*node) => updated.tree.replace(*node, property),
                _ => {
                    replaced.into_iter().try_for_each(|node| updated.tree.remove(node))?;
                    updated.tree.append(destination, property)
                }
            }
        })?;
        updated.tree.remove(source)?;
        *self = updated;
        Ok(())
    }

    pub fn localized(&self, name: (&str, &str)) -> impl Iterator<Item = (&str, &str)> + use<'_> {
        let language = (self.tree.namespace_str(self.tree.xml_namespace()), "lang");
        self.values(name)
            .filter_map(|value| value.array().and_then(|(kind, items)| matches!(kind, RdfCollectionType::Alt).then_some(items)))
            .flatten()
            .filter_map(move |value| value.select(Step::Qualifier(language))?.literal().zip(value.literal()))
    }

    pub fn text(&self, name: (&str, &str)) -> impl Iterator<Item = Option<&str>> + use<'_> {
        self.property(name).map(|node| match self.tree.attribute_node(node) {
            Some(attribute) => Some(attribute.value()),
            None => self.tree.attributes(node).is_empty().then(|| self.tree.text_content_str(node)).flatten(),
        })
    }

    fn properties(&self, name: Option<NameId>) -> impl Iterator<Item = Node> + '_ {
        self.property_nodes()
            .filter(move |&node| name.is_some_and(|name| self.tree.node_name(node) == Some(name)))
    }

    fn property_nodes(&self) -> impl Iterator<Item = Node> + '_ {
        self.descriptions().flat_map(move |node| {
            self.tree.attribute_nodes(node).filter(move |&attribute| {
                !self.tree.node_name(attribute).is_some_and(|name| {
                    let (local, namespace) = self.tree.name_ns_str(name);
                    namespace == self.tree.namespace_str(self.tree.xml_namespace())
                        || (namespace == Namespace::Rdf.url() && local != "type")
                })
            }).chain(self.tree.children(node).filter(move |&child| self.tree.is_element(child)))
        })
    }

    pub(crate) fn remove_properties(&mut self, matches: impl Fn((&str, &str)) -> bool) -> Result<usize, PdfError> {
        let removed = self.property_nodes()
            .filter(|&node| self.tree.node_name(node).is_some_and(|name| matches(self.tree.name_ns_str(name))))
            .collect::<Vec<_>>();
        let count = removed.len();
        removed.into_iter().try_for_each(|node| self.tree.remove(node))?;
        Ok(count)
    }

    pub(crate) fn edit_property(&mut self, name: (&str, &str), edit: impl FnOnce(&mut Xot, Node) -> Result<(), PdfError>) -> Result<(), PdfError> {
        let (namespace, local) = name;
        let mut characters = local.chars();
        (characters.next().is_some_and(|first| first.is_xml_name_start() && first != ':')
            && characters.all(|character| character.is_xml_name() && character != ':')
            && !namespace.is_empty()
            && namespace != self.tree.namespace_str(self.tree.xml_namespace())
            && (namespace != Namespace::Rdf.url() || local == "type")
            && namespace.chars().all(|character| character.is_xml_char()))
            .then_some(())
            .ok_or_else(|| invalid(&format!("{{{namespace}}}{local}")))?;
        let properties = self.property(name).collect::<Vec<_>>();
        let mut updated = self.clone();
        let description = properties.first().and_then(|&node| updated.tree.parent(node)).map_or_else(|| updated.description(), Ok)?;
        let tree = &mut updated.tree;
        let property = match properties.as_slice() {
            [property] if !tree.is_attribute_node(*property) => *property,
            [] | [_] => {
                let namespace = tree.add_namespace(name.0);
                let name_id = tree.add_name_ns(name.1, namespace);
                let node = appended(tree, description, name_id)?;
                properties.first().map(|&attribute| {
                    let text = tree.attribute_node(attribute).map(|value| value.value().to_owned()).unwrap_or_default();
                    tree.remove_attribute(description, name_id);
                    tree.append_text(node, &text)
                }).transpose()?;
                node
            }
            _ => Err(invalid(&format!("multiple values for {{{namespace}}}{local}")))?,
        };
        edit(tree, property)?;
        updated.rdf = rdf_node(&updated.tree, updated.document)?;
        *self = updated;
        Ok(())
    }

    fn description(&mut self) -> Result<Node, PdfError> {
        let existing = self.descriptions().next();
        existing.map_or_else(|| {
            let rdf = self.tree.add_namespace(Namespace::Rdf.url());
            let description_name = self.tree.add_name_ns("Description", rdf);
            let about_name = self.tree.add_name_ns("about", rdf);
            let description = appended(&mut self.tree, self.rdf, description_name)?;
            bind_prefix(&mut self.tree, description, rdf, true);
            self.tree.set_attribute(description, about_name, "");
            Ok(description)
        }, Ok)
    }

    fn descriptions(&self) -> impl Iterator<Item = Node> + '_ {
        let namespace = self.tree.namespace(Namespace::Rdf.url());
        let name = |local| namespace.and_then(|namespace| self.tree.name_ns(local, namespace));
        let description = name("Description");
        let about = name("about");
        let blank = [name("nodeID"), name("ID")];
        let subject = move |node| about.and_then(|about| self.tree.get_attribute(node, about)).unwrap_or_default();
        let descriptions = || self.tree.children(self.rdf).filter(move |&node| {
            description.is_some_and(|name| self.tree.node_name(node) == Some(name))
                && blank.into_iter().flatten().all(|name| self.tree.get_attribute(node, name).is_none())
        });
        let primary = descriptions().map(subject).find(|subject| subject.is_empty()).or_else(|| descriptions().map(subject).unique().exactly_one().ok());
        descriptions().filter(move |&node| primary == Some(subject(node)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn missing(name: &str) -> PdfError { PdfError::Named { name: Arc::from(name), refusal: Refusal::Metadata } }

fn invalid(name: &str) -> PdfError { PdfError::Named { name: Arc::from(name), refusal: Refusal::MetadataProperty } }

fn rdf_node(tree: &Xot, document: Node) -> Result<Node, PdfError> {
    (!tree.is_removed(document) && tree.is_document(document)).then_some(()).ok_or_else(|| missing("XMP document"))?;
    let root = tree.document_element(document)?;
    let name = |node| tree.node_name(node).map(|name| tree.name_ns_str(name));
    let rdf = ("RDF", Namespace::Rdf.url());
    match name(root) {
        Some(root_name) if root_name == rdf => Some(root),
        Some(("xmpmeta" | "xapmeta", XMP)) => tree.children(root).filter(|&node| name(node) == Some(rdf)).exactly_one().ok(),
        _ => None,
    }.ok_or_else(|| missing("rdf:RDF"))
}

fn path_value<'xml>(value: Value<'xml>, path: &[Step<'_>]) -> Result<Value<'xml>, PdfError> {
    value.at(path).ok_or_else(|| invalid(&format!("XMP path {path:?} has no unique match")))
}

fn donor(tree: &mut Xot, packet: &str) -> Result<(Node, Node), PdfError> {
    let document = tree.parse(packet).map_err(xot::Error::from)?;
    let rdf = rdf_node(tree, document)?;
    let value = tree.children(rdf)
        .find(|&node| tree.is_element(node))
        .and_then(|description| tree.children(description).filter(|&node| tree.is_element(node)).exactly_one().ok())
        .ok_or_else(|| missing("RDF writer value"))?;
    Ok((document, value))
}

fn replace_value(tree: &mut Xot, target: Node, source: Node) -> Result<(), PdfError> {
    let previous = Value { tree, node: target };
    let revised = Value { tree, node: source };
    let unqualified = revised.qualifiers().next().is_none();
    let plain_literal = revised.literal().filter(|_| unqualified).map(str::to_owned);
    let uri = revised.uri().filter(|_| unqualified).map(str::to_owned);
    match (previous.literal(), previous.uri(), plain_literal, uri) {
        (Some(_), _, Some(text), _) => set_literal(tree, target, &text),
        (_, Some(_), _, Some(uri)) => {
            let rdf = tree.add_namespace(Namespace::Rdf.url());
            let resource = tree.add_name_ns("resource", rdf);
            Ok(tree.set_attribute(target, resource, uri))
        }
        _ if tree.is_attribute_node(target) => Err(invalid("a compact RDF attribute requires literal text")),
        _ if previous.qualifiers().next().is_some() => Err(invalid("replacement would discard qualifiers of the target RDF value")),
        _ => {
            let name = tree.node_name(target).ok_or_else(|| missing("RDF value name"))?;
            let namespace = tree.namespace_for_name(name);
            let replacement = tree.clone_with_prefixes(source);
            tree.element_mut(replacement).ok_or_else(|| missing("RDF writer value"))?.set_name(name);
            tree.replace(target, replacement)?;
            bind_prefix(tree, replacement, namespace, false);
            Ok(())
        }
    }
}

fn appended(tree: &mut Xot, parent: Node, name: NameId) -> Result<Node, xot::Error> {
    let node = tree.new_element(name);
    tree.append(parent, node)?;
    let namespace = tree.namespace_for_name(name);
    bind_prefix(tree, node, namespace, false);
    Ok(node)
}

fn bind_prefix(tree: &mut Xot, node: Node, namespace: NamespaceId, attribute: bool) {
    (namespace != tree.no_namespace()
        && !tree.namespaces_in_scope(node).any(|(prefix, bound)| bound == namespace && (!attribute || prefix != tree.empty_prefix()))).then(|| {
        let known = Namespace::PREDEFINED.iter().find(|known| known.url() == tree.namespace_str(namespace)).map(Namespace::prefix);
        let prefix = known.filter(|known| tree.prefix(known).and_then(|prefix| tree.namespace_for_prefix(node, prefix)).is_none()).map(str::to_owned)
            .unwrap_or_else(|| (0_u64..).map(|index| format!("n{index}")).find(|prefix| tree.prefix(prefix).is_none()).unwrap_or_default());
        let prefix = tree.add_prefix(&prefix);
        tree.set_namespace(node, prefix, namespace);
    });
}

fn set_literal(tree: &mut Xot, property: Node, text: &str) -> Result<(), PdfError> {
    text.chars().all(|character| character.is_xml_char()).then_some(()).ok_or_else(|| invalid("literal contains an invalid XML character"))?;
    match tree.attribute_node_mut(property) {
        Some(attribute) => Ok(attribute.set_value(text)),
        None => tree.text_content_mut(property).map(|literal| literal.set(text)).ok_or_else(|| missing("literal XMP property")),
    }
}

fn localized_item(tree: &mut Xot, parent: Node, item: NameId, lang: NameId, language: &str, text: &str) -> Result<(), PdfError> {
    let node = tree.new_element(item);
    match language.eq_ignore_ascii_case("x-default") {
        true => tree.prepend(parent, node),
        false => tree.append(parent, node),
    }?;
    let namespace = tree.namespace_for_name(item);
    bind_prefix(tree, node, namespace, false);
    tree.set_attribute(node, lang, language);
    set_literal(tree, node, text)
}
