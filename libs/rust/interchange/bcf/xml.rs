use core::cell::RefCell;
use core::hash::Hash;
use core::iter;
use std::borrow::Cow;

use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth, Itertools as _};
use jiff::fmt::temporal::Pieces;
use jiff::{Timestamp, civil};
use newtype_uuid::{GenericUuid as _, TypedUuid, TypedUuidKind};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use sha2::digest::Output;
use sha2::digest::consts::U16;
use sha2::{Digest as _, Sha256};
use typed_path::{Utf8UnixComponent, Utf8UnixPath};
use uuid::{Builder, Uuid};
use validated::Validated;
use xot::output::xml::{Declaration, Parameters};
use xot::{Node, Xot};
use zip::CompressionMethod;
use zip::result::ZipError;

use crate::{ASPECT_RATIO, BcfError, Constraint, Document, FILE, GUID, Guid, IS_EXTERNAL, ORTHOGONAL_CAMERA, PERSPECTIVE_CAMERA, PROJECT_INFO, Placement, TOPIC, Text};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [VALUES]

pub(super) trait Simple: Sized {
    fn decode(text: &str) -> Result<Self, BcfError>;
    fn encode(&self) -> Cow<'_, str>;
}

impl Simple for f64 {
    fn decode(text: &str) -> Result<Self, BcfError> {
        text.parse::<Self>()
            .map_err(|source| BcfError::Number { text: text.into(), source })
            .and_then(|number| number.is_finite().ok_or(BcfError::Constrained(Constraint::Finite(number))).map(|()| number))
    }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}

impl Simple for i32 {
    fn decode(text: &str) -> Result<Self, BcfError> { text.parse().map_err(|source| BcfError::Integer { text: text.into(), source }) }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}

impl Simple for bool {
    fn decode(text: &str) -> Result<Self, BcfError> {
        match text {
            "true" | "1" => Ok(true),
            "false" | "0" => Ok(false),
            _ => Err(BcfError::Constrained(Constraint::Boolean(text.into()))),
        }
    }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}

impl Simple for Either<Timestamp, civil::DateTime> {
    fn decode(text: &str) -> Result<Self, BcfError> {
        Pieces::parse(text)
            .and_then(|pieces| {
                let stated = pieces.date().to_datetime(pieces.time().unwrap_or_default());
                pieces.to_numeric_offset().map_or(Ok(Self::Right(stated)), |offset| offset.to_timestamp(stated).map(Self::Left))
            })
            .map_err(|source| BcfError::Timestamp { text: text.into(), source })
    }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}

impl<K> Simple for TypedUuid<K>
where K: TypedUuidKind
{
    fn decode(text: &str) -> Result<Self, BcfError> { text.parse::<Uuid>().map(Self::from_untyped_uuid).map_err(|source| BcfError::Uuid { text: text.into(), source }) }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}

// --- [OCCURRENCE]

pub(super) trait Codec: Sized {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError>;
    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError>;
    fn present(_: &Xot, _: Node) -> bool { true }
}

impl<T> Codec for T
where T: Simple
{
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        let text = reader.xot.string_value(node);
        Validated::from(reader.local_name(node).and_then(|element| Self::decode(text.trim()).map_err(reader.malformed(element))))
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { writer.xot.append_text(node, &self.encode()).map_err(writer.xml()) }

    fn present(xot: &Xot, node: Node) -> bool { holds_text(xot, node) }
}

impl Codec for () {
    fn read(_: &Reader<'_>, _: Node) -> Validated<Self, BcfError> { Validated::Good(()) }

    fn write(&self, _: &mut Writer<'_>, _: Node) -> Result<(), BcfError> { Ok(()) }
}

pub(super) trait Occurs: Sized {
    type Item;
    fn occurs(items: Vec<Self::Item>) -> Option<Self>;
    fn items(&self) -> impl Iterator<Item = &Self::Item>;
}

impl<T> Occurs for T
where T: Codec
{
    type Item = Self;

    fn occurs(items: Vec<Self>) -> Option<Self> { items.into_iter().next() }

    fn items(&self) -> impl Iterator<Item = &Self> { iter::once(self) }
}

impl<T> Occurs for Option<T>
where T: Codec
{
    type Item = T;

    fn occurs(items: Vec<T>) -> Option<Self> { Some(items.into_iter().next()) }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for Vec<T>
where T: Codec
{
    type Item = T;

    fn occurs(items: Self) -> Option<Self> { Some(items) }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for NEVec<T>
where T: Codec
{
    type Item = T;

    fn occurs(items: Vec<T>) -> Option<Self> { Self::try_from_vec(items) }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for IndexSet<T>
where T: Codec + Hash + Eq
{
    type Item = T;

    fn occurs(items: Vec<T>) -> Option<Self> { Some(items.into_iter().collect()) }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

// --- [RECORDS]

pub(super) trait Keyed<K>: Sized {
    fn read_keyed(reader: &Reader<'_>, node: Node, key: K) -> Validated<Self, BcfError>;
    fn write_keyed(&self, key: K, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError>;
}

impl<K, T> Keyed<K> for T
where T: Codec
{
    fn read_keyed(reader: &Reader<'_>, node: Node, _: K) -> Validated<Self, BcfError> { Self::read(reader, node) }

    fn write_keyed(&self, _: K, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.write(writer, node) }
}

macro_rules! codec {
    (@read $reader:ident $node:ident inline $field:ident) => { Codec::read($reader, $node) };
    (@read $reader:ident $node:ident $method:ident $field:ident ($($argument:expr),+)) => { $reader.$method($node, $($argument),+) };
    (@read $reader:ident $node:ident $method:ident $field:ident ($($argument:expr),+) = default) => {
        $reader.$method::<Option<_>>($node, $($argument),+).map(Option::unwrap_or_default)
    };
    (@write $writer:ident $node:ident inline $field:ident) => { Codec::write($field, $writer, $node)? };
    (@write $writer:ident $node:ident $method:ident $field:ident ($($argument:expr),+)) => { $writer.$method($node, $($argument,)+ $field)? };
    (@write $writer:ident $node:ident $method:ident $field:ident ($($argument:expr),+) = default) => {
        <_ as PartialEq>::ne($field, &Default::default()).then(|| $writer.$method($node, $($argument,)+ $field)).transpose()?
    };
    (@join $value:expr) => { $value };
    (@join $value:expr, $($rest:expr),+) => { $value.map2(codec!(@join $($rest),+), |head, tail| (head, tail)) };
    (@pattern $field:ident) => { $field };
    (@pattern $field:ident, $($rest:ident),+) => { ($field, codec!(@pattern $($rest),+)) };
    ($($record:ty { $($method:ident $field:ident $(($($argument:expr),+))? $(= $default:tt)?),+ $(,)? })+) => {$(
        impl Codec for $record {
            fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
                codec!(@join $(codec!(@read reader node $method $field $(($($argument),+))? $(= $default)?)),+)
                    .map(|codec!(@pattern $($field),+)| Self { $($field),+ })
            }

            fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
                let Self { $($field),+ } = self;
                $(codec!(@write writer node $method $field $(($($argument),+))? $(= $default)?);)+
                Ok(())
            }
        }
    )+};
}

// --- [SERVICES] ------------------------------------------------------------------------

pub(super) struct Reader<'xml> {
    pub(super) xot: &'xml Xot,
    pub(super) entry: &'xml str,
    pub(super) open: &'xml (dyn Fn(&str) -> Result<Box<[u8]>, ZipError> + 'xml),
    pub(super) upgrade: Option<&'xml RefCell<IndexMap<TypedUuid<Document>, Document>>>,
}

impl Reader<'_> {
    pub(super) fn local_name(&self, node: Node) -> Result<&str, BcfError> {
        self.xot.node_name(node).map(|name| self.xot.local_name_str(name)).ok_or_else(|| BcfError::Xml { entry: self.entry.into(), source: xot::Error::NotElement(node) })
    }

    pub(super) fn refused(&self, element: &str, text: Option<&str>) -> BcfError { BcfError::Element { entry: self.entry.into(), element: element.into(), text: text.map(Into::into) } }

    fn malformed(&self, element: &str) -> impl FnOnce(BcfError) -> BcfError { move |source| BcfError::Content { entry: self.entry.into(), element: element.into(), source: Box::new(source) } }

    fn occurs<T>(&self, items: Validated<Vec<T::Item>, BcfError>, element: &str) -> Validated<T, BcfError>
    where T: Occurs {
        items.ok().map_or_else(Validated::Fail, |found| T::occurs(found).map_or_else(|| Validated::fail(self.refused(element, None)), Validated::Good))
    }

    pub(super) fn element<T>(&self, node: Node, ancestors: &[&'static str], element: &'static str) -> Validated<T, BcfError>
    where T: Occurs<Item: Codec> {
        self.occurs(
            elements(self.xot, node, ancestors)
                .into_iter()
                .flat_map(|ancestor| named(self.xot, ancestor, element))
                .filter(|&child| T::Item::present(self.xot, child))
                .map(|child| T::Item::read(self, child))
                .collect(),
            element,
        )
    }

    pub(super) fn attribute<T>(&self, node: Node, ancestors: &[&'static str], attribute: &'static str) -> Validated<T, BcfError>
    where T: Occurs<Item: Simple> {
        let xot = self.xot;
        self.occurs(
            elements(xot, node, ancestors)
                .into_iter()
                .filter_map(|ancestor| xot.name(attribute).and_then(|id| xot.get_attribute(ancestor, id)))
                .map(str::trim)
                .filter(|text| !text.is_empty())
                .map(|text| T::Item::decode(text).map_err(self.malformed(attribute)))
                .collect(),
            attribute,
        )
    }

    pub(super) fn keyed<K, V>(&self, node: Node, ancestors: &[&'static str], element: &'static str, index: Option<&'static str>) -> Validated<IndexMap<TypedUuid<K>, V>, BcfError>
    where
        K: TypedUuidKind,
        TypedUuid<K>: Into<Guid>,
        V: Keyed<TypedUuid<K>>,
    {
        let entries = elements(self.xot, node, ancestors)
            .into_iter()
            .flat_map(|ancestor| named(self.xot, ancestor, element))
            .map(|child| {
                self.attribute::<TypedUuid<K>>(child, &[], GUID).ok().map_or_else(Validated::Fail, |key| {
                    index.map_or(Validated::Good(None), |rank| self.element::<Option<i32>>(child, &[], rank)).map2(V::read_keyed(self, child, key), |rank, value| (key, (rank, value)))
                })
            })
            .collect::<Validated<Vec<_>, _>>();
        entries
            .ok()
            .map_or_else(Validated::Fail, |entries| unique(self.entry, entries))
            .map(|ranked| ranked.sorted_by(|_, (left, _), _, (right, _)| left.cmp(right)).map(|(key, (_, value))| (key, value)).collect())
    }

    pub(super) fn set<K>(&self, node: Node, ancestors: &[&'static str], element: &'static str) -> Validated<IndexSet<TypedUuid<K>>, BcfError>
    where
        K: TypedUuidKind,
        TypedUuid<K>: Into<Guid>,
    {
        self.keyed::<K, ()>(node, ancestors, element, None).map(|held| held.into_keys().collect())
    }

    pub(super) fn file(&self, name: &str) -> Result<Box<[u8]>, BcfError> {
        let entry = resolve(self.entry, name)?;
        (self.open)(&entry).map_err(archive_error(&entry))
    }
}

pub(super) struct Writer<'xml> {
    pub(super) xot: &'xml mut Xot,
    pub(super) entry: &'xml str,
    pub(super) store: &'xml (dyn Fn(&str, &[u8], Output<Sha256>, CompressionMethod) -> Result<(), BcfError> + 'xml),
}

impl<'xml> Writer<'xml> {
    pub(super) fn xml(&self) -> impl Fn(xot::Error) -> BcfError + use<'xml> {
        let entry = self.entry;
        move |source| BcfError::Xml { entry: entry.into(), source }
    }

    pub(super) fn append(&mut self, parent: Node, name: &str) -> Result<Node, BcfError> { appended(self.xot, parent, name).map_err(self.xml()) }

    pub(super) fn text(&mut self, node: Node, element: &'static str, text: &str) -> Result<(), BcfError> {
        let child = self.append(node, element)?;
        self.xot.append_text(child, text).map_err(self.xml())
    }

    fn ancestors(&mut self, node: Node, ancestors: &[&str]) -> Result<Node, BcfError> { ancestor(self.xot, node, ancestors).map_err(self.xml()) }

    pub(super) fn element<T>(&mut self, node: Node, ancestors: &[&'static str], element: &'static str, value: &T) -> Result<(), BcfError>
    where T: Occurs<Item: Codec> {
        value.items().try_for_each(|item| {
            let held = self.ancestors(node, ancestors)?;
            let child = self.append(held, element)?;
            item.write(self, child)
        })
    }

    pub(super) fn attribute<T>(&mut self, node: Node, ancestors: &[&'static str], attribute: &'static str, value: &T) -> Result<(), BcfError>
    where T: Occurs<Item: Simple> {
        let name = self.xot.add_name(attribute);
        value.items().try_for_each(|item| {
            let target = self.ancestors(node, ancestors)?;
            self.xot.set_attribute(target, name, item.encode());
            Ok(())
        })
    }

    pub(super) fn keyed<K, V>(&mut self, node: Node, ancestors: &[&'static str], element: &'static str, index: Option<&'static str>, entries: &IndexMap<TypedUuid<K>, V>) -> Result<(), BcfError>
    where
        K: TypedUuidKind,
        TypedUuid<K>: Into<Guid>,
        V: Keyed<TypedUuid<K>>,
    {
        iter::zip(0_i32.., entries).try_for_each(|(position, (&key, value))| {
            let held = self.ancestors(node, ancestors)?;
            let child = self.append(held, element)?;
            self.attribute(child, &[], GUID, &key)?;
            value.write_keyed(key, self, child)?;
            index.map_or(Ok(()), |rank| self.element(child, &[], rank, &position))
        })
    }

    pub(super) fn set<K>(&mut self, node: Node, ancestors: &[&'static str], element: &'static str, keys: &IndexSet<TypedUuid<K>>) -> Result<(), BcfError>
    where
        K: TypedUuidKind,
        TypedUuid<K>: Into<Guid>,
    {
        self.keyed(node, ancestors, element, None, &keys.iter().map(|&key| (key, ())).collect::<IndexMap<_, _>>())
    }

    pub(super) fn file(&self, name: &str, content: &[u8], method: CompressionMethod) -> Result<(), BcfError> { (self.store)(&resolve(self.entry, name)?, content, Sha256::digest(content), method) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENTRIES]

pub(super) fn required<T>(found: Validated<Option<T>, BcfError>, entry: &str) -> Validated<T, BcfError> {
    found.ok().map_or_else(Validated::Fail, |held| held.map_or_else(|| Validated::fail(archive_error(entry)(ZipError::FileNotFound)), Validated::Good))
}

pub(super) fn sides<L, R>(reader: &Reader<'_>, left_found: Validated<Option<L>, BcfError>, right_found: Validated<Option<R>, BcfError>, element: &str) -> Validated<EitherOrBoth<L, R>, BcfError> {
    match left_found.map2(right_found, |left, right| (left, right)) {
        Validated::Good((Some(left), Some(right))) => Validated::Good(EitherOrBoth::Both(left, right)),
        Validated::Good((Some(left), None)) => Validated::Good(EitherOrBoth::Left(left)),
        Validated::Good((None, Some(right))) => Validated::Good(EitherOrBoth::Right(right)),
        Validated::Good((None, None)) => Validated::fail(reader.refused(element, None)),
        Validated::Fail(failures) => Validated::Fail(failures),
    }
}

pub(super) fn document<T>(
    open: &(dyn Fn(&str) -> Result<Box<[u8]>, ZipError> + '_),
    upgrade: Option<&RefCell<IndexMap<TypedUuid<Document>, Document>>>,
    (entry, root): (&str, &'static str),
    read: impl FnOnce(&Reader<'_>, Node) -> Validated<T, BcfError>,
) -> Validated<Option<T>, BcfError> {
    const EXTERNAL: &str = "isExternal";
    const REFERENCE: &str = "DocumentReference";
    const REFERENCED: &str = "ReferencedDocument";
    let xml = |source| BcfError::Xml { entry: entry.into(), source };
    let unreferenced = || BcfError::Element { entry: entry.into(), element: REFERENCED.into(), text: None };
    let rename = |xot: &mut Xot, node: Node, name: &str| {
        let id = xot.add_name(name);
        xot.set_element_name(node, id);
    };
    let derived = |parts: &[&[u8]]| {
        let digest = parts.iter().fold(Sha256::new(), Sha256::chain_update).finalize();
        Builder::from_custom_bytes(digest.split::<U16>().0.into()).into_uuid()
    };
    let documents = |xot: &mut Xot, document_element: Node, held: &RefCell<IndexMap<TypedUuid<Document>, Document>>| -> Result<(), BcfError> {
        let (external, guid) = (xot.add_name(EXTERNAL), xot.add_name(GUID));
        xot.descendants(document_element).collect::<Vec<_>>().into_iter().enumerate().try_for_each(|(position, node)| {
            let local = xot.node_name(node).map(|id| xot.local_name_str(id));
            let linked = (local == Some(REFERENCED)).then(|| xot.parent(node)).flatten().and_then(|holder| xot.get_attribute(holder, external)).map(bool::decode).transpose()?;
            match (local, linked) {
                (Some(REFERENCE), _) if xot.get_attribute(node, guid).is_none() => {
                    xot.set_attribute(node, guid, derived(&[entry.as_bytes(), &position.to_le_bytes()]).to_string());
                    Ok(())
                }
                (Some(REFERENCED), Some(true)) => {
                    rename(xot, node, "Url");
                    Ok(())
                }
                (Some(REFERENCED), Some(false) | None) => {
                    let location = resolve(entry, xot.string_value(node).trim())?;
                    let content = open(&location).map_err(archive_error(&location))?;
                    let filename = Text::try_new(Utf8UnixPath::new(&location).file_name().unwrap_or(&location))?;
                    let identity = TypedUuid::<Document>::from_untyped_uuid(derived(&[filename.as_bytes(), &content]));
                    rename(xot, node, "DocumentGuid");
                    xot.text_content_mut(node).ok_or_else(unreferenced)?.set(identity.to_string());
                    drop(held.borrow_mut().insert(identity, Document { filename, description: None, content }));
                    Ok(())
                }
                _ => Ok(()),
            }
        })
    };
    let upgraded = |xot: &mut Xot, document: Node| -> Result<(), xot::Error> {
        const VISIBILITY_PATH: &[&str] = &["Components", "Visibility"];
        const DEFAULT_VISIBILITY: &str = "DefaultVisibility";
        const UPGRADES: [(&[&str], &str, &str, &[&str]); 9] = [
            (&["Header"], FILE, FILE, &["Header", "Files"]),
            (&[TOPIC], "ReferenceLink", "ReferenceLink", &[TOPIC, "ReferenceLinks"]),
            (&[TOPIC], "Labels", "Label", &[TOPIC, "Labels"]),
            (&[TOPIC], REFERENCE, REFERENCE, &[TOPIC, "DocumentReferences"]),
            (&[TOPIC], "RelatedTopic", "RelatedTopic", &[TOPIC, "RelatedTopics"]),
            (&[], "Comment", "Comment", &[TOPIC, "Comments"]),
            (&[], "Viewpoints", "ViewPoint", &[TOPIC, "Viewpoints"]),
            (&[], "Bitmap", "Bitmap", &["Bitmaps"]),
            (&["Components"], "ViewSetupHints", "ViewSetupHints", VISIBILITY_PATH),
        ];
        let document_element = xot.document_element(document)?;
        let namespace = xot.node_name(document_element).map_or_else(|| xot.no_namespace(), |id| xot.namespace_for_name(id));
        xot.name_ns("ProjectExtension", namespace).filter(|&expected| xot.node_name(document_element) == Some(expected)).into_iter().for_each(|_| rename(xot, document_element, PROJECT_INFO.1));
        let default_visibility = xot.add_name(DEFAULT_VISIBILITY);
        UPGRADES.iter().try_for_each(|&(parents, child, renamed, ancestors)| -> Result<(), xot::Error> {
            let tree = &*xot;
            let moved = elements(tree, document_element, parents).into_iter().flat_map(|parent| named(tree, parent, child)).collect::<Vec<_>>();
            moved.iter().try_for_each(|&node| xot.detach(node))?;
            let unstated = ancestors == VISIBILITY_PATH && elements(xot, document_element, ancestors).is_empty();
            let target = (!moved.is_empty()).then(|| ancestor(xot, document_element, ancestors)).transpose()?;
            target.filter(|_| unstated).into_iter().for_each(|holder| xot.set_attribute(holder, default_visibility, "true"));
            target.into_iter().cartesian_product(moved).try_for_each(|(holder, node)| {
                rename(xot, node, renamed);
                xot.append(holder, node)
            })
        })?;
        let (external, is_external) = (xot.add_name(EXTERNAL), xot.add_name(IS_EXTERNAL));
        let cameras = [ORTHOGONAL_CAMERA, PERSPECTIVE_CAMERA].map(|name| xot.name_ns(name, namespace));
        let aspect_ratio = xot.name_ns(ASPECT_RATIO, namespace);
        xot.descendants(document_element).collect::<Vec<_>>().into_iter().try_for_each(|node| -> Result<(), xot::Error> {
            xot.get_attribute(node, external).map(str::to_owned).into_iter().for_each(|value| {
                xot.set_attribute(node, is_external, value);
            });
            let is_camera = xot.node_name(node).is_some_and(|id| cameras.contains(&Some(id)));
            if is_camera && xot.children(node).filter_map(|child| xot.node_name(child)).all(|name| Some(name) != aspect_ratio) {
                let ratio = appended(xot, node, ASPECT_RATIO)?;
                xot.append_text(ratio, "1")
            } else {
                Ok(())
            }
        })
    };
    match open(entry) {
        Err(ZipError::FileNotFound) => Validated::Good(None),
        Err(source) => Validated::fail(archive_error(entry)(source)),
        Ok(bytes) => {
            let mut xot = Xot::new();
            let parsed = try bikeshed Result<Node, BcfError> {
                let document = xot.parse_bytes(&bytes).map_err(|source| xml(source.into()))?;
                upgrade.map_or(Ok(()), |held| try bikeshed Result<(), BcfError> {
                    upgraded(&mut xot, document).map_err(xml)?;
                    let element = xot.document_element(document).map_err(xml)?;
                    documents(&mut xot, element, held)?;
                })?;
                document
            };
            let reader = Reader { xot: &xot, entry, open, upgrade };
            parsed.map_or_else(Validated::fail, |document| {
                named(reader.xot, document, root).next().map_or_else(|| Validated::fail(reader.refused(root, None)), |element| read(&reader, element).map(Some))
            })
        }
    }
}

pub(super) fn stored(
    store: &(dyn Fn(&str, &[u8], Output<Sha256>, CompressionMethod) -> Result<(), BcfError> + '_),
    (entry, root): (&str, &'static str),
    write: impl FnOnce(&mut Writer<'_>, Node) -> Result<(), BcfError>,
) -> Result<(), BcfError> {
    let mut xot = Xot::new();
    let name = xot.add_name(root);
    let element = xot.new_element(name);
    let mut writer = Writer { xot: &mut xot, entry, store };
    let document = writer.xot.new_document_with_element(element).map_err(writer.xml())?;
    write(&mut writer, element)?;
    let text = writer
        .xot
        .serialize_xml_string(Parameters { declaration: Some(Declaration { encoding: Some("UTF-8".to_owned()), standalone: None }), ..Parameters::default() }, document)
        .map_err(writer.xml())?;
    store(entry, text.as_bytes(), Sha256::digest(&text), CompressionMethod::Deflated)
}

pub(super) fn resolve(entry: &str, name: &str) -> Result<String, BcfError> {
    let unix = name.replace('\\', "/");
    (!Utf8UnixPath::new(&unix).is_absolute())
        .then(|| Utf8UnixPath::new(entry).with_file_name(&unix))
        .ok_or_else(|| BcfError::Entry { entry: name.into(), placement: Placement::Escaping })
        .and_then(|joined| normalized(joined.as_str()))
}

pub(super) fn normalized(name: &str) -> Result<String, BcfError> {
    let unix = name.replace('\\', "/");
    Utf8UnixPath::new(&unix)
        .components()
        .try_fold(Vec::new(), |mut parts, component| match component {
            Utf8UnixComponent::CurDir => Some(parts),
            Utf8UnixComponent::Normal(segment) => {
                parts.push(segment);
                Some(parts)
            }
            Utf8UnixComponent::ParentDir => parts.pop().map(|_| parts),
            Utf8UnixComponent::RootDir => None,
        })
        .map(|parts| parts.join("/"))
        .ok_or_else(|| BcfError::Entry { entry: name.into(), placement: Placement::Escaping })
}

pub(super) fn unique<K, V>(entry: &str, entries: Vec<(TypedUuid<K>, V)>) -> Validated<IndexMap<TypedUuid<K>, V>, BcfError>
where
    K: TypedUuidKind,
    TypedUuid<K>: Into<Guid>,
{
    entries
        .iter()
        .map(|&(key, _)| key)
        .duplicates()
        .map(|key| BcfError::Duplicate { entry: entry.into(), guid: key.into() })
        .try_into_nonempty_iter()
        .map(NonEmptyIterator::collect::<NEVec<_>>)
        .map_or_else(|| Validated::Good(entries.into_iter().collect()), Validated::Fail)
}

pub(super) fn archive_error(entry: &str) -> impl Fn(ZipError) -> BcfError { move |source| BcfError::Archive { entry: entry.into(), source } }

// --- [TREES]

pub(super) fn holds_text(xot: &Xot, node: Node) -> bool { xot.descendants(node).filter_map(|child| xot.text_str(child)).any(|text| !text.trim().is_empty()) }

pub(super) fn named(xot: &Xot, node: Node, name: &str) -> impl Iterator<Item = Node> {
    xot.children(node).filter(move |&child| xot.element(child).is_some_and(|element| xot.local_name_str(element.name()) == name))
}

fn elements(xot: &Xot, node: Node, ancestors: &[&str]) -> Vec<Node> { ancestors.iter().fold(Vec::from([node]), |nodes, name| nodes.into_iter().flat_map(|parent| named(xot, parent, name)).collect()) }

fn appended(xot: &mut Xot, parent: Node, name: &str) -> Result<Node, xot::Error> {
    let id = xot.add_name(name);
    let child = xot.new_element(id);
    xot.append(parent, child).map(|()| child)
}

fn ancestor(xot: &mut Xot, node: Node, names: &[&str]) -> Result<Node, xot::Error> {
    names.iter().try_fold(node, |parent, &name| {
        let found = xot.children(parent).find(|&child| xot.element(child).is_some_and(|element| xot.local_name_str(element.name()) == name));
        found.map_or_else(|| appended(xot, parent, name), Ok)
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(super) use codec;
