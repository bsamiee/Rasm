use core::ops::Range;
use std::sync::Arc;

use itertools::{EitherOrBoth, Itertools as _};
use xmlparser::XmlCharExt as _;
use xmp_writer::{Array, Element, LangId, Namespace, RdfCollectionType, XmpWriter};
use xot::{NameId, NamespaceId, Node, Xot};

use super::value::{Step, Value};
use crate::{PdfError, Refusal};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Xmp {
    tree: Arc<Xot>,
    document: Node,
    rdf: Node,
}

impl Xmp {
    pub fn new(writer: XmpWriter<'_>) -> Result<Self, PdfError> { Self::parse(writer.finish(None).as_bytes()) }

    pub fn parse(bytes: &[u8]) -> Result<Self, PdfError> {
        let mut tree = Xot::new();
        let document = tree.parse(str::from_utf8(bytes)?.trim_start_matches('\u{feff}')).map_err(xot::Error::from)?;
        let rdf = rdf_node(&tree, document)?;
        Ok(Self { tree: Arc::new(tree), document, rdf })
    }

    #[must_use]
    pub fn xml(&self) -> (&Xot, Node) { (&self.tree, self.document) }

    pub fn serialize(&self) -> Result<String, PdfError> { Ok(self.tree.to_string(self.document)?) }

    pub(super) fn apply<T>(before: Option<&Self>, after: Option<&Self>, change: impl FnOnce(Option<Vec<u8>>) -> Result<T, PdfError>) -> Result<Option<T>, PdfError> {
        match (before, after) {
            (None, None) => Ok(None),
            (Some(_), None) => change(None).map(Some),
            (Some(previous), Some(revised)) if Arc::ptr_eq(&previous.tree, &revised.tree) => Ok(None),
            (original, Some(revised)) => {
                let text = revised.serialize()?;
                (original.map(Self::serialize).transpose()?.as_ref() != Some(&text)).then(|| change(Some(text.into_bytes()))).transpose()
            }
        }
    }

    // --- [PROPERTY_LOOKUP]

    pub fn property(&self, (namespace, local): (&str, &str)) -> impl Iterator<Item = Node> + use<'_> {
        let name = self.tree.namespace(namespace).and_then(|namespace| self.tree.name_ns(local, namespace));
        name.into_iter().flat_map(move |name| self.properties(name))
    }

    pub fn values(&self, name: (&str, &str)) -> impl Iterator<Item = Value<'_>> + use<'_> { self.property(name).map(|node| Value { tree: &self.tree, node }) }

    pub fn localized(&self, name: (&str, &str)) -> impl Iterator<Item = (&str, &str)> + use<'_> {
        self.values(name).flat_map(Value::alternatives).filter_map(|item| item.language().zip(item.literal()))
    }

    pub fn text(&self, name: (&str, &str)) -> impl Iterator<Item = Option<&str>> + use<'_> { self.values(name).map(Value::literal) }

    fn properties(&self, name: NameId) -> impl Iterator<Item = Node> + '_ { self.property_nodes().filter(move |&node| self.tree.node_name(node) == Some(name)) }

    fn property_nodes(&self) -> impl Iterator<Item = Node> + '_ {
        self.descriptions().flat_map(move |node| {
            self.tree
                .attribute_nodes(node)
                .filter(move |&attribute| {
                    !self.tree.node_name(attribute).is_some_and(|name| {
                        let (local, namespace) = self.tree.name_ns_str(name);
                        namespace == self.tree.namespace_str(self.tree.xml_namespace()) || (namespace == Namespace::Rdf.url() && local != "type")
                    })
                })
                .chain(self.tree.children(node).filter(move |&child| self.tree.is_element(child)))
        })
    }

    fn descriptions(&self) -> impl Iterator<Item = Node> + '_ {
        let namespace = self.tree.namespace(Namespace::Rdf.url());
        let lookup = |local| namespace.and_then(|id| self.tree.name_ns(local, id));
        let description = lookup("Description");
        let about = lookup("about");
        let blank = [lookup("nodeID"), lookup("ID")];
        let subject = move |node| about.and_then(|id| self.tree.get_attribute(node, id)).filter(|value| !value.is_empty());
        let descriptions = || {
            self.tree
                .children(self.rdf)
                .filter(move |&node| description.is_some_and(|name| self.tree.node_name(node) == Some(name)) && blank.into_iter().flatten().all(|name| self.tree.get_attribute(node, name).is_none()))
        };
        let primary = descriptions().map(subject).dedup().exactly_one().ok().flatten();
        descriptions().filter(move |&node| primary == subject(node))
    }

    // --- [PROPERTY_EDITS]

    pub fn set_text(&mut self, name: (&str, &str), text: &str) -> Result<(), PdfError> {
        let target = self
            .values(name)
            .at_most_one()
            .map_err(|matches| Refusal::MetadataProperty.named(format!("{} XMP properties with name {name:?}", matches.count())))?
            .map(|value| value.literal().map(|_| value.base().node).ok_or_else(|| Refusal::MetadataProperty.named("expected a literal property")))
            .transpose()?;
        match target {
            Some(node) => set_literal(Arc::make_mut(&mut self.tree), node, text.to_owned()),
            None => self.edit_property(name, |tree, node| set_literal(tree, node, text.to_owned())),
        }
    }

    pub fn set_localized(&mut self, name: (&str, &str), (language, text): (&str, &str)) -> Result<(), PdfError> {
        (!language.is_empty() && language.chars().all(|character| character.is_xml_char())).ok_or_else(|| Refusal::MetadataProperty.named("alt-text language"))?;
        let item = self.values(name).exactly_one().ok().and_then(|value| value.at(&[Step::Language(language)])).and_then(|value| value.literal().map(|_| value.base().node));
        match item {
            Some(target) => set_literal(Arc::make_mut(&mut self.tree), target, text.to_owned()),
            None => self.edit_property(name, |tree, property| localize(tree, property, language, text.to_owned(), None)),
        }
    }

    pub fn write<'schema>(&mut self, name: (&str, &str), path: &[Step<'_>], write: impl FnOnce(Element<'_, 'schema>)) -> Result<(), PdfError> {
        self.edit_property(name, |tree, node| {
            let target = path_value(Value { tree, node }, path)?.base().node;
            let mut writer = XmpWriter::new();
            write(writer.element("value", Namespace::Rdf));
            let (document, source) = donor(tree, writer)?;
            replace_value(tree, target, source)?;
            Ok(tree.remove(document)?)
        })
    }

    pub fn splice<'schema>(&mut self, name: (&str, &str), path: &[Step<'_>], range: Range<usize>, write: impl FnOnce(&mut Array<'_, 'schema>)) -> Result<(), PdfError> {
        self.edit_property(name, |tree, property| {
            let value = path_value(Value { tree, node: property }, path)?;
            let (kind, array) = value.array_node().ok_or_else(|| Refusal::MetadataProperty.named("expected an RDF array"))?;
            let items = value.items(array).map(|item| item.node).collect::<Vec<_>>();
            let removed = items.get(range.clone()).ok_or_else(|| Refusal::MetadataProperty.named(format!("array range {range:?} exceeds {} items", items.len())))?;
            let anchor = items.get(range.end).copied();
            let mut writer = XmpWriter::new();
            write(&mut writer.element("value", Namespace::Rdf).array(kind));
            let (document, source) = donor(tree, writer)?;
            let source = Value { tree, node: source };
            let (_, inserted) = source.array().ok_or_else(|| Refusal::MetadataProperty.named("expected an RDF array"))?;
            let additions = inserted.map(|item| item.node).collect::<Vec<_>>();
            removed.iter().copied().zip_longest(additions).try_for_each(|change| match (change.map_right(|node| tree.clone_with_prefixes(node)), anchor) {
                (EitherOrBoth::Both(old, new), _) => tree.replace(old, new),
                (EitherOrBoth::Left(old), _) => tree.remove(old),
                (EitherOrBoth::Right(new), Some(before)) => tree.insert_before(before, new),
                (EitherOrBoth::Right(new), None) => tree.append(array, new),
            })?;
            Ok(tree.remove(document)?)
        })
    }

    pub fn remove(&mut self, (namespace, local): (&str, &str)) -> Result<usize, PdfError> { self.remove_properties(|candidate| candidate == (local, namespace)) }

    pub(crate) fn remove_properties(&mut self, matches: impl Fn((&str, &str)) -> bool) -> Result<usize, PdfError> {
        let removed = self.property_nodes().filter(|&node| self.tree.node_name(node).is_some_and(|name| matches(self.tree.name_ns_str(name)))).collect::<Vec<_>>();
        let count = removed.len();
        removed.into_iter().try_for_each(|node| Arc::make_mut(&mut self.tree).remove(node))?;
        Ok(count)
    }

    pub fn merge(&mut self, writer: XmpWriter<'_>) -> Result<(), PdfError> {
        let mut updated = self.clone();
        let document = Arc::make_mut(&mut updated.tree).parse(&writer.finish(None)).map_err(xot::Error::from)?;
        let description = writer_description(&updated.tree, document)?;
        let properties = updated.tree.children(description).filter_map(|node| updated.tree.element(node).map(|element| (element.name(), node))).collect::<Vec<_>>();
        properties.iter().try_for_each(|&(name, value)| {
            let node = updated.property_element(name)?;
            let target = Value { tree: &updated.tree, node }.base().node;
            replace_value(Arc::make_mut(&mut updated.tree), target, value)
        })?;
        Arc::make_mut(&mut updated.tree).remove(document)?;
        *self = updated;
        Ok(())
    }

    // --- [RDF_ELEMENTS]

    pub(crate) fn edit_property(&mut self, (namespace, local): (&str, &str), edit: impl FnOnce(&mut Xot, Node) -> Result<(), PdfError>) -> Result<(), PdfError> {
        let mut characters = local.chars();
        (characters.next().is_some_and(|first| first.is_xml_name_start() && first != ':')
            && characters.all(|character| character.is_xml_name() && character != ':')
            && !namespace.is_empty()
            && namespace != self.tree.namespace_str(self.tree.xml_namespace())
            && (namespace != Namespace::Rdf.url() || local == "type")
            && namespace.chars().all(|character| character.is_xml_char()))
        .ok_or_else(|| Refusal::MetadataProperty.named(format!("{{{namespace}}}{local}")))?;
        let mut updated = self.clone();
        let tree = Arc::make_mut(&mut updated.tree);
        let ns = tree.add_namespace(namespace);
        let name = tree.add_name_ns(local, ns);
        let property = updated.property_element(name)?;
        edit(Arc::make_mut(&mut updated.tree), property)?;
        *self = updated;
        Ok(())
    }

    fn property_element(&mut self, name: NameId) -> Result<Node, PdfError> {
        let existing = self.properties(name).at_most_one().map_err(|matches| Refusal::MetadataProperty.named(format!("{} XMP properties with name {name:?}", matches.count())))?;
        match existing {
            Some(node) if self.tree.is_element(node) => Ok(node),
            Some(attribute) => {
                let tree = Arc::make_mut(&mut self.tree);
                let description = tree.parent(attribute).ok_or_else(|| Refusal::Metadata.named("rdf:Description"))?;
                let text = tree.attributes_mut(description).remove(name).ok_or_else(|| Refusal::Metadata.named("RDF attribute"))?;
                let node = appended(tree, description, name)?;
                tree.append_text(node, &text)?;
                Ok(node)
            }
            None => {
                let description = self.description()?;
                appended(Arc::make_mut(&mut self.tree), description, name)
            }
        }
    }

    fn description(&mut self) -> Result<Node, PdfError> {
        let existing = self.descriptions().next();
        existing.map_or_else(
            || {
                let tree = Arc::make_mut(&mut self.tree);
                let rdf = tree.add_namespace(Namespace::Rdf.url());
                let description_name = tree.add_name_ns("Description", rdf);
                let about = tree.add_name_ns("about", rdf);
                let description = appended(tree, self.rdf, description_name)?;
                bind_prefix(tree, description, rdf, true)?;
                tree.set_attribute(description, about, "");
                Ok(description)
            },
            Ok,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RDF_NODES]

fn rdf_node(tree: &Xot, document: Node) -> Result<Node, PdfError> {
    let root = tree.document_element(document)?;
    let name = |node| tree.node_name(node).map(|name| tree.name_ns_str(name));
    let rdf = ("RDF", Namespace::Rdf.url());
    match name(root) {
        Some(root_name) if root_name == rdf => Some(root),
        Some(("xmpmeta" | "xapmeta", "adobe:ns:meta/")) => tree.children(root).filter(|&node| name(node) == Some(rdf)).exactly_one().ok(),
        _ => None,
    }
    .ok_or_else(|| Refusal::Metadata.named("rdf:RDF"))
}

fn path_value<'xml>(value: Value<'xml>, path: &[Step<'_>]) -> Result<Value<'xml>, PdfError> {
    value.at(path).ok_or_else(|| Refusal::MetadataProperty.named(format!("XMP path {path:?} has no unique match")))
}

fn writer_description(tree: &Xot, document: Node) -> Result<Node, PdfError> {
    tree.children(rdf_node(tree, document)?).find(|&node| tree.is_element(node)).ok_or_else(|| Refusal::Metadata.named("rdf:Description"))
}

// --- [PROPERTY_VALUES]

fn donor(tree: &mut Xot, writer: XmpWriter<'_>) -> Result<(Node, Node), PdfError> {
    let document = tree.parse(&writer.finish(None)).map_err(xot::Error::from)?;
    let description = writer_description(tree, document)?;
    let value = tree.children(description).filter(|&node| tree.is_element(node)).exactly_one().map_err(|matches| Refusal::Metadata.named(format!("{} RDF writer values", matches.count())))?;
    Ok((document, value))
}

fn replace_value(tree: &mut Xot, target: Node, source: Node) -> Result<(), PdfError> {
    let previous = Value { tree, node: target };
    let revised = Value { tree, node: source };
    let unqualified = revised.qualifiers().next().is_none();
    let translations = revised
        .alternatives()
        .map(|item| {
            let qualified = item.qualifiers().nth(1).map(|_| item.node);
            Some((item.language()?.to_owned(), item.literal()?.to_owned(), qualified))
        })
        .collect::<Option<Vec<_>>>();
    match (previous.literal(), previous.uri(), revised.literal(), revised.uri(), translations) {
        (_, _, _, _, Some(items)) if unqualified && !items.is_empty() => items.into_iter().try_for_each(|(language, text, qualified)| localize(tree, target, &language, text, qualified)),
        (Some(_), _, Some(text), ..) if unqualified => {
            let text = text.to_owned();
            set_literal(tree, target, text)
        }
        (_, Some(_), _, Some(uri), _) if unqualified => {
            let uri = uri.to_owned();
            let rdf = tree.add_namespace(Namespace::Rdf.url());
            let resource = tree.add_name_ns("resource", rdf);
            tree.set_attribute(target, resource, uri);
            Ok(())
        }
        _ if tree.is_attribute_node(target) => Err(Refusal::MetadataProperty.named("a compact RDF attribute requires literal text")),
        _ if previous.qualifiers().next().is_some() => Err(Refusal::MetadataProperty.named("replacement would discard qualifiers of the target RDF value")),
        _ => {
            let name = tree.get_element_name(target);
            let namespace = tree.namespace_for_name(name);
            let replacement = tree.clone_with_prefixes(source);
            tree.set_element_name(replacement, name);
            tree.replace(target, replacement)?;
            bind_prefix(tree, replacement, namespace, false)
        }
    }
}

fn set_literal(tree: &mut Xot, property: Node, text: String) -> Result<(), PdfError> {
    text.chars().all(|character| character.is_xml_char()).ok_or_else(|| Refusal::MetadataProperty.named("literal contains an invalid XML character"))?;
    match tree.attribute_node_mut(property) {
        Some(attribute) => attribute.set_value(text),
        None => tree.text_content_mut(property).ok_or_else(|| Refusal::Metadata.named("literal XMP property"))?.set(text),
    }
    Ok(())
}

// --- [XML_NAMESPACES]

fn appended(tree: &mut Xot, parent: Node, name: NameId) -> Result<Node, PdfError> {
    let node = tree.new_element(name);
    tree.append(parent, node)?;
    let namespace = tree.namespace_for_name(name);
    bind_prefix(tree, node, namespace, false)?;
    Ok(node)
}

fn bind_prefix(tree: &mut Xot, node: Node, namespace: NamespaceId, attribute: bool) -> Result<(), PdfError> {
    let present = tree.namespaces_in_scope(node).any(|(prefix, bound)| bound == namespace && (!attribute || prefix != tree.empty_prefix()));
    (!present && namespace != tree.no_namespace())
        .then(|| {
            let known = Namespace::PREDEFINED.iter().find(|known| known.url() == tree.namespace_str(namespace)).map(Namespace::prefix);
            let available = |prefix: &str| tree.prefix(prefix).is_none_or(|prefix| !tree.is_prefix_defined(node, prefix));
            let candidate = known.filter(|prefix| available(prefix)).map_or_else(
                || {
                    (0..=tree.namespaces_in_scope(node).count())
                        .map(|index| format!("n{index}"))
                        .find(|prefix| available(prefix))
                        .ok_or_else(|| Refusal::MetadataProperty.named("XML namespace prefix"))
                },
                |prefix| Ok(prefix.to_owned()),
            )?;
            let prefix = tree.add_prefix(&candidate);
            tree.set_namespace(node, prefix, namespace);
            Ok::<_, PdfError>(())
        })
        .transpose()?;
    Ok(())
}

// --- [LOCALIZATION]

fn localize(tree: &mut Xot, property: Node, language: &str, text: String, qualified: Option<Node>) -> Result<(), PdfError> {
    let base = Value { tree, node: property }.base();
    let target = base.node;
    let existing = base.array_node();
    let namespace = tree.add_namespace(Namespace::Rdf.url());
    let item = tree.add_name_ns("li", namespace);
    let lang = tree.add_name_ns("lang", tree.xml_namespace());
    let alt = match existing {
        Some((RdfCollectionType::Alt, node)) => Ok(node),
        Some(_) => Err(Refusal::MetadataProperty.named("expected an rdf:Alt")),
        None if tree.is_attribute_node(target) => Err(Refusal::MetadataProperty.named("a compact RDF attribute requires literal text")),
        None => {
            let previous = tree.attributes_mut(target).remove(lang);
            let literal = tree.text_content_str(target).filter(|_| tree.attributes(target).is_empty()).ok_or_else(|| Refusal::MetadataProperty.named("expected a literal or rdf:Alt"))?.to_owned();
            tree.first_child(target).map(|child| tree.remove(child)).transpose()?;
            let name = tree.add_name_ns(RdfCollectionType::Alt.rdf_type(), namespace);
            let alt = appended(tree, target, name)?;
            let original = previous.as_deref().unwrap_or(LangId::default().0);
            ((!literal.is_empty() || previous.is_some()) && !language.eq_ignore_ascii_case(original)).then(|| localized_item(tree, alt, item, lang, original, literal)).transpose()?;
            Ok(alt)
        }
    }?;
    let selected =
        Value { tree, node: target }.translations(language).at_most_one().map_err(|matches| Refusal::MetadataProperty.named(format!("{} alt-text values for {language}", matches.count())))?;
    let destination = match selected {
        Some(value) => {
            value.literal().ok_or_else(|| Refusal::MetadataProperty.named("expected a literal alt-text item"))?;
            let (container, literal) = (value.node, value.base().node);
            set_literal(tree, literal, text)?;
            container
        }
        None => localized_item(tree, alt, item, lang, language, text)?,
    };
    qualified
        .map(|source| {
            let current = Value { tree, node: destination };
            current.qualifiers().nth(1).is_none().ok_or_else(|| Refusal::MetadataProperty.named("conflicting qualifiers on an alt-text item"))?;
            let replacement = tree.clone_with_prefixes(source);
            tree.replace(destination, replacement)?;
            Ok::<_, PdfError>(())
        })
        .transpose()?;
    Ok(())
}

fn localized_item(tree: &mut Xot, parent: Node, item: NameId, lang: NameId, language: &str, text: String) -> Result<Node, PdfError> {
    let node = tree.new_element(item);
    match tree.first_child(parent) {
        Some(first) if language.eq_ignore_ascii_case(LangId::default().0) => tree.insert_before(first, node),
        _ => tree.append(parent, node),
    }?;
    let namespace = tree.namespace_for_name(item);
    bind_prefix(tree, node, namespace, false)?;
    tree.set_attribute(node, lang, language);
    set_literal(tree, node, text)?;
    Ok(node)
}
