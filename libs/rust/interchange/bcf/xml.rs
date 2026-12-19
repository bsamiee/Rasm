use core::cell::RefCell;
use core::hash::Hash;
use core::iter;
use std::borrow::Cow;
use std::collections::HashSet;

use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth, Itertools as _};
use jiff::fmt::temporal::Pieces;
use jiff::{Timestamp, civil};
use newtype_uuid::{GenericUuid as _, TypedUuid, TypedUuidKind};
use nonempty_collections::NEVec;
use sha2::Sha256;
use sha2::digest::Output;
use typed_path::Utf8UnixPath;
use uuid::Uuid;
use validated::Validated;
use xot::output::xml::{Declaration, Parameters};
use xot::{Node, Xot};
use zip::CompressionMethod;
use zip::result::ZipError;

use crate::archive::{ReadEntry, WriteEntry, archive_error, resolve};
use crate::issues::Document;
use crate::markup::IS_EXTERNAL;
use crate::{BcfError, Collision, Constraint, Guid};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod legacy;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const GUID: &str = "Guid";

// --- [TYPES] ---------------------------------------------------------------------------

// --- [VALUES]

#[nutype::nutype(
    sanitize(trim),
    validate(with = |text: &str| -> Result<(), BcfError> { (!text.is_empty()).ok_or(BcfError::Constrained(Constraint::Text)) }, error = BcfError),
    derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Display, AsRef, Deref, Borrow, FromStr, TryFrom, Into)
)]
pub struct Text(String);

impl Simple for Text {
    fn decode(text: &str) -> Result<Self, BcfError> { Self::try_new(text) }

    fn encode(&self) -> Cow<'_, str> { Cow::Borrowed(self.as_str()) }
}

pub(crate) trait Simple: Sized {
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

pub(crate) trait Codec: Sized {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError>;
    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError>;
    fn present(_: &Xot, _: Node) -> bool { true }
}

impl<T> Codec for T
where T: Simple
{
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        Validated::from(Self::decode(reader.text(node).trim()).map_err(|source| reader.local_name(node).map_or_else(|invalid| invalid, |element| reader.malformed(element)(source))))
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { writer.xot.append_text(node, &self.encode()).map_err(writer.xml()) }

    fn present(xot: &Xot, node: Node) -> bool { holds_text(xot, node) }
}

pub(crate) trait Occurs: Sized {
    type Item;
    fn collect(items: impl Iterator<Item = Option<Validated<Self::Item, BcfError>>>, refuse: impl Fn(Option<&str>) -> BcfError) -> Validated<Self, BcfError>;
    fn items(&self) -> impl Iterator<Item = &Self::Item>;
}

pub(crate) trait AndThen<T, E> {
    fn and_then<U>(self, next: impl FnOnce(T) -> Validated<U, E>) -> Validated<U, E>;
}

impl<T, E> AndThen<T, E> for Validated<T, E> {
    fn and_then<U>(self, next: impl FnOnce(T) -> Validated<U, E>) -> Validated<U, E> { self.ok().map_or_else(Validated::Fail, next) }
}

impl<T> Occurs for T
where T: Codec
{
    type Item = Self;

    fn collect(items: impl Iterator<Item = Option<Validated<Self, BcfError>>>, refuse: impl Fn(Option<&str>) -> BcfError) -> Validated<Self, BcfError> {
        Option::<Self>::collect(items, &refuse).and_then(|value| Validated::from(value.ok_or_else(|| refuse(None))))
    }

    fn items(&self) -> impl Iterator<Item = &Self> { iter::once(self) }
}

impl<T> Occurs for Option<T>
where T: Codec
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Option<Validated<T, BcfError>>>, refuse: impl Fn(Option<&str>) -> BcfError) -> Validated<Self, BcfError> {
        match items.at_most_one() {
            Ok(found) => found.flatten().map_or(Validated::Good(None), |item| item.map(Some)),
            Err(repeated) => repeated.flatten().map(|item| item.map(drop)).chain([Validated::fail(refuse(Some("multiple values")))]).collect::<Validated<(), _>>().map(|()| None),
        }
    }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for Vec<T>
where T: Codec
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Option<Validated<T, BcfError>>>, _: impl Fn(Option<&str>) -> BcfError) -> Validated<Self, BcfError> { items.flatten().collect() }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for NEVec<T>
where T: Codec
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Option<Validated<T, BcfError>>>, refuse: impl Fn(Option<&str>) -> BcfError) -> Validated<Self, BcfError> {
        items.flatten().collect::<Validated<Vec<_>, _>>().and_then(|values| Validated::from(Self::try_from_vec(values).ok_or_else(|| refuse(None))))
    }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for IndexSet<T>
where T: Codec + Hash + Eq
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Option<Validated<T, BcfError>>>, _: impl Fn(Option<&str>) -> BcfError) -> Validated<Self, BcfError> { items.flatten().collect() }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

// --- [RECORDS]

pub(crate) trait Keyed: Sized + TypedUuidKind {
    fn key(reader: &Reader<'_>, node: Node, _: usize) -> Validated<TypedUuid<Self>, BcfError> { reader.attribute(node, &[], GUID) }
    fn read_keyed(reader: &Reader<'_>, node: Node, key: TypedUuid<Self>) -> Validated<Self, BcfError>;
    fn write_keyed(&self, key: TypedUuid<Self>, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError>;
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

pub(crate) struct Reader<'xml> {
    pub(crate) xot: &'xml Xot,
    entry: &'xml Utf8UnixPath,
    archive: &'xml dyn ReadEntry,
    pub(crate) upgrade: Option<&'xml RefCell<IndexMap<TypedUuid<Document>, Document>>>,
}

impl Reader<'_> {
    pub(crate) fn text(&self, node: Node) -> Cow<'_, str> { self.xot.text_content_str(node).map_or_else(|| Cow::Owned(self.xot.string_value(node)), Cow::Borrowed) }

    pub(crate) fn local_name(&self, node: Node) -> Result<&str, BcfError> {
        self.xot.node_name(node).map(|name| self.xot.local_name_str(name)).ok_or_else(|| BcfError::Xml { entry: self.entry.as_str().into(), source: xot::Error::NotElement(node) })
    }

    pub(crate) fn refused(&self, element: &str, text: Option<&str>) -> BcfError { BcfError::Element { entry: self.entry.as_str().into(), element: element.into(), text: text.map(Into::into) } }

    fn malformed(&self, element: &str) -> impl FnOnce(BcfError) -> BcfError { move |source| BcfError::Content { entry: self.entry.as_str().into(), element: element.into(), source: Box::new(source) } }

    pub(crate) fn element<T>(&self, node: Node, ancestors: &[&'static str], element: &'static str) -> Validated<T, BcfError>
    where T: Occurs<Item: Codec> {
        T::collect(self.children(node, ancestors, element).map(|child| T::Item::present(self.xot, child).then(|| T::Item::read(self, child))), |text| self.refused(element, text))
    }

    fn children(&self, node: Node, ancestors: &[&str], name: &str) -> impl Iterator<Item = Node> { elements(self.xot, node, ancestors).flat_map(move |parent| named(self.xot, parent, name)) }

    pub(crate) fn attribute<T>(&self, node: Node, ancestors: &[&'static str], attribute: &'static str) -> Validated<T, BcfError>
    where T: Occurs<Item: Simple> {
        let xot = self.xot;
        T::collect(
            xot.name(attribute)
                .into_iter()
                .flat_map(|name| elements(xot, node, ancestors).filter_map(move |ancestor| xot.get_attribute(ancestor, name)))
                .map(str::trim)
                .map(|text| (!text.is_empty()).then(|| Validated::from(T::Item::decode(text).map_err(self.malformed(attribute))))),
            |text| self.refused(attribute, text),
        )
    }

    pub(crate) fn keyed<T>(&self, node: Node, ancestors: &[&'static str], element: &'static str, index: Option<&'static str>) -> Validated<IndexMap<TypedUuid<T>, T>, BcfError>
    where
        T: Keyed,
        TypedUuid<T>: Into<Guid>,
    {
        let entries = self.children(node, ancestors, element).enumerate().map(|(position, child)| {
            T::key(self, child, position)
                .and_then(|key| index.map_or(Validated::Good(None), |rank| self.element::<Option<i32>>(child, &[], rank)).map2(T::read_keyed(self, child, key), |rank, value| (key, (rank, value))))
        });
        unique(self.entry.as_str(), entries).map(|ranked| {
            match index {
                Some(_) => ranked.sorted_by(|_, (left, _), _, (right, _)| left.cmp(right)),
                None => ranked.into_iter(),
            }
            .map(|(key, (_, value))| (key, value))
            .collect()
        })
    }

    pub(crate) fn set<K>(&self, node: Node, ancestors: &[&'static str], element: &'static str) -> Validated<IndexSet<TypedUuid<K>>, BcfError>
    where
        K: TypedUuidKind,
        TypedUuid<K>: Into<Guid>,
    {
        unique(self.entry.as_str(), self.children(node, ancestors, element).map(|child| self.attribute(child, &[], GUID).map(|key| (key, ())))).map(|held| held.into_keys().collect())
    }

    pub(crate) fn identifies<K>(&self, found: TypedUuid<K>, expected: Option<TypedUuid<K>>) -> Validated<TypedUuid<K>, BcfError>
    where
        K: TypedUuidKind,
        TypedUuid<K>: Into<Guid>,
    {
        match expected {
            Some(expected) if found != expected => Validated::fail(BcfError::MismatchedGuid { entry: self.entry.as_str().into(), expected: expected.into(), found: found.into() }),
            _ => Validated::Good(found),
        }
    }

    pub(crate) fn legacy_key<K>(&self, node: Node, position: usize) -> Validated<TypedUuid<K>, BcfError>
    where K: TypedUuidKind {
        let declared = self.xot.name(GUID).and_then(|name| self.xot.get_attribute(node, name));
        match (self.upgrade, declared) {
            (Some(_), None) => Validated::Good(TypedUuid::from_untyped_uuid(legacy::derive_guid(&[self.entry.as_str().as_bytes(), &(position as u64).to_le_bytes()]))),
            _ => self.attribute(node, &[], GUID),
        }
    }

    pub(crate) fn file(&self, name: &str) -> Result<Box<[u8]>, BcfError> {
        let entry = resolve(self.entry, name)?;
        self.archive.read(&entry).map_err(archive_error(entry.as_str()))
    }

    pub(crate) fn external(&self, node: Node) -> Validated<Option<bool>, BcfError> {
        let stated = self.attribute(node, &[], IS_EXTERNAL);
        self.upgrade.map_or(Validated::Good(None), |_| self.attribute(node, &[], "isExternal")).map2(stated, Option::or)
    }

    pub(crate) fn attachment(&self, held: &RefCell<IndexMap<TypedUuid<Document>, Document>>, name: &str) -> Result<TypedUuid<Document>, BcfError> {
        let path = resolve(self.entry, name)?;
        let content = self.archive.read(&path).map_err(archive_error(path.as_str()))?;
        let filename = Text::try_new(path.file_name().unwrap_or(path.as_str()))?;
        let identity = TypedUuid::from_untyped_uuid(legacy::derive_guid(&[&(filename.len() as u64).to_le_bytes(), filename.as_bytes(), &content]));
        held.borrow_mut().entry(identity).or_insert(Document { filename, description: None, content });
        Ok(identity)
    }

    pub(crate) fn document<T>(&self, name: &str, root: &'static str, read: impl FnOnce(&Reader<'_>, Node) -> Validated<T, BcfError>) -> Validated<T, BcfError> {
        resolve(self.entry, name).map_or_else(Validated::fail, |entry| XmlFile::new(entry.as_str(), root).required(self.archive, self.upgrade, read))
    }
}

pub(crate) struct Writer<'xml> {
    pub(crate) xot: &'xml mut Xot,
    entry: &'xml Utf8UnixPath,
    archive: &'xml mut dyn WriteEntry,
}

impl<'xml> Writer<'xml> {
    pub(crate) fn xml(&self) -> impl Fn(xot::Error) -> BcfError + use<'xml> {
        let entry = self.entry.as_str();
        move |source| BcfError::Xml { entry: entry.into(), source }
    }

    pub(crate) fn append(&mut self, parent: Node, name: &str) -> Result<Node, BcfError> { appended(self.xot, parent, name).map_err(self.xml()) }

    pub(crate) fn text(&mut self, node: Node, element: &'static str, text: &str) -> Result<(), BcfError> {
        let child = self.append(node, element)?;
        self.xot.append_text(child, text).map_err(self.xml())
    }

    fn children<T>(
        &mut self,
        node: Node,
        ancestors: &[&str],
        element: &str,
        mut items: impl Iterator<Item = T>,
        mut write: impl FnMut(&mut Self, Node, T) -> Result<(), BcfError>,
    ) -> Result<(), BcfError> {
        items.next().map_or(Ok(()), |first| {
            let parent = ancestor(self.xot, node, ancestors).map_err(self.xml())?;
            let name = self.xot.add_name(element);
            iter::chain([first], items).try_for_each(|item| {
                let child = self.xot.new_element(name);
                self.xot.append(parent, child).map_err(self.xml())?;
                write(self, child, item)
            })
        })
    }

    pub(crate) fn element<T>(&mut self, node: Node, ancestors: &[&'static str], element: &'static str, value: &T) -> Result<(), BcfError>
    where T: Occurs<Item: Codec> {
        self.children(node, ancestors, element, value.items(), |writer, child, item| item.write(writer, child))
    }

    pub(crate) fn attribute<T>(&mut self, node: Node, ancestors: &[&'static str], attribute: &'static str, value: &T) -> Result<(), BcfError>
    where T: Occurs<Item: Simple> {
        value.items().last().map_or(Ok(()), |item| {
            let target = ancestor(self.xot, node, ancestors).map_err(self.xml())?;
            let name = self.xot.add_name(attribute);
            self.xot.set_attribute(target, name, item.encode());
            Ok(())
        })
    }

    pub(crate) fn keyed<'entries, T>(
        &mut self,
        node: Node,
        ancestors: &[&'static str],
        element: &'static str,
        index: Option<&'static str>,
        entries: impl IntoIterator<Item = (&'entries TypedUuid<T>, &'entries T)>,
    ) -> Result<(), BcfError>
    where
        T: Keyed + 'entries,
    {
        self.children(node, ancestors, element, iter::zip(0_i32.., entries), |writer, child, (position, (&key, value))| {
            writer.attribute(child, &[], GUID, &key)?;
            value.write_keyed(key, writer, child)?;
            index.map_or(Ok(()), |rank| writer.element(child, &[], rank, &position))
        })
    }

    pub(crate) fn set<K>(&mut self, node: Node, ancestors: &[&'static str], element: &'static str, keys: &IndexSet<TypedUuid<K>>) -> Result<(), BcfError>
    where K: TypedUuidKind {
        self.children(node, ancestors, element, keys.iter(), |writer, child, key| writer.attribute(child, &[], GUID, key))
    }

    pub(crate) fn file(&mut self, name: &str, content: &[u8], digest: Option<Output<Sha256>>, method: CompressionMethod) -> Result<(), BcfError> {
        self.archive.store(&resolve(self.entry, name)?, content, digest, method)
    }

    pub(crate) fn document(&mut self, name: &str, root: &'static str, write: impl FnOnce(&mut Writer<'_>, Node) -> Result<(), BcfError>) -> Result<(), BcfError> {
        let entry = resolve(self.entry, name)?;
        XmlFile::new(entry.as_str(), root).write(self.archive, write)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENTRIES]

pub(crate) fn sides<L, R>(reader: &Reader<'_>, left_found: Validated<Option<L>, BcfError>, right_found: Validated<Option<R>, BcfError>, element: &str) -> Validated<EitherOrBoth<L, R>, BcfError> {
    match left_found.map2(right_found, |left, right| (left, right)) {
        Validated::Good((Some(left), Some(right))) => Validated::Good(EitherOrBoth::Both(left, right)),
        Validated::Good((Some(left), None)) => Validated::Good(EitherOrBoth::Left(left)),
        Validated::Good((None, Some(right))) => Validated::Good(EitherOrBoth::Right(right)),
        Validated::Good((None, None)) => Validated::fail(reader.refused(element, None)),
        Validated::Fail(failures) => Validated::Fail(failures),
    }
}

#[derive(Clone, Copy)]
pub(crate) struct XmlFile<'path> {
    pub(crate) path: &'path str,
    root: &'static str,
    legacy_root: Option<&'static str>,
}

impl<'path> XmlFile<'path> {
    pub(crate) const fn new(path: &'path str, root: &'static str) -> Self { Self { path, root, legacy_root: None } }

    pub(crate) const fn with_legacy_root(self, root: &'static str) -> Self { Self { legacy_root: Some(root), ..self } }

    pub(crate) const fn at(self, path: &str) -> XmlFile<'_> { XmlFile { path, root: self.root, legacy_root: self.legacy_root } }

    pub(crate) fn required<T>(
        self,
        archive: &dyn ReadEntry,
        upgrade: Option<&RefCell<IndexMap<TypedUuid<Document>, Document>>>,
        read: impl FnOnce(&Reader<'_>, Node) -> Validated<T, BcfError>,
    ) -> Validated<T, BcfError> {
        self.read(archive, upgrade, read).and_then(|held| Validated::from(held.ok_or_else(|| archive_error(self.path)(ZipError::FileNotFound))))
    }

    pub(crate) fn read<T>(
        self,
        archive: &dyn ReadEntry,
        upgrade: Option<&RefCell<IndexMap<TypedUuid<Document>, Document>>>,
        read: impl FnOnce(&Reader<'_>, Node) -> Validated<T, BcfError>,
    ) -> Validated<Option<T>, BcfError> {
        let Self { path, root, legacy_root } = self;
        let entry = Utf8UnixPath::new(path);
        match archive.read(entry) {
            Err(ZipError::FileNotFound) => Validated::Good(None),
            Err(source) => Validated::fail(archive_error(path)(source)),
            Ok(bytes) => {
                let mut xot = Xot::new();
                let xml = |source| BcfError::Xml { entry: path.into(), source };
                let parsed = try bikeshed Result<Node, BcfError> {
                    let document = xot.parse_bytes(&bytes).map_err(|source| xml(source.into()))?;
                    let element = xot.document_element(document).map_err(xml)?;
                    let found = xot.node_name(element).map(|name| xot.local_name_str(name));
                    let expected = upgrade.and(legacy_root);
                    found.filter(|&name| name == root || Some(name) == expected).ok_or_else(|| BcfError::Element { entry: path.into(), element: root.into(), text: found.map(Into::into) })?;
                    upgrade.map(|_| legacy::convert(&mut xot, element, entry)).transpose()?;
                    element
                };
                parsed.map_or_else(Validated::fail, |element| read(&Reader { xot: &xot, entry, archive, upgrade }, element).map(Some))
            }
        }
    }

    pub(crate) fn write(self, archive: &mut dyn WriteEntry, write: impl FnOnce(&mut Writer<'_>, Node) -> Result<(), BcfError>) -> Result<(), BcfError> {
        let mut xot = Xot::new();
        let name = xot.add_name(self.root);
        let element = xot.new_element(name);
        let entry = Utf8UnixPath::new(self.path);
        let mut writer = Writer { xot: &mut xot, entry, archive };
        let document = writer.xot.new_document_with_element(element).map_err(writer.xml())?;
        write(&mut writer, element)?;
        let text = writer
            .xot
            .serialize_xml_string(Parameters { declaration: Some(Declaration { encoding: Some("UTF-8".to_owned()), standalone: None }), ..Parameters::default() }, document)
            .map_err(writer.xml())?;
        writer.archive.store(entry, text.as_bytes(), None, CompressionMethod::Deflated)
    }
}

pub(crate) fn unique<K, V>(entry: &str, entries: impl Iterator<Item = Validated<(TypedUuid<K>, V), BcfError>>) -> Validated<IndexMap<TypedUuid<K>, V>, BcfError>
where
    K: TypedUuidKind,
    TypedUuid<K>: Into<Guid>,
{
    let mut index = IndexMap::with_capacity(entries.size_hint().0);
    let mut repeated = HashSet::new();
    entries
        .map(|record| {
            record.and_then(|(key, value)| match index.entry(key) {
                indexmap::map::Entry::Occupied(_) if repeated.insert(key) => Validated::fail(BcfError::Duplicate { entry: entry.into(), collision: Collision::Guid(key.into()) }),
                indexmap::map::Entry::Occupied(_) => Validated::Good(()),
                indexmap::map::Entry::Vacant(vacant) => {
                    vacant.insert(value);
                    Validated::Good(())
                }
            })
        })
        .collect::<Validated<(), _>>()
        .map(|()| index)
}

// --- [TREES]

pub(crate) fn holds_text(xot: &Xot, node: Node) -> bool {
    xot.text_content_str(node).map_or_else(|| xot.descendants(node).filter_map(|child| xot.text_str(child)).any(|text| !text.trim().is_empty()), |text| !text.trim().is_empty())
}

pub(crate) fn named(xot: &Xot, node: Node, name: &str) -> impl Iterator<Item = Node> {
    let name = xot.name_ns(name, namespace(xot, node));
    xot.children(node).filter(move |&child| name.is_some_and(|expected| xot.node_name(child) == Some(expected)))
}

fn elements(xot: &Xot, node: Node, ancestors: &[&str]) -> impl Iterator<Item = Node> + use<> {
    ancestors.iter().fold(Either::Left(iter::once(node)), |parent, name| Either::Right(parent.flat_map(|ancestor| named(xot, ancestor, name)).collect::<Vec<_>>().into_iter()))
}

fn appended(xot: &mut Xot, parent: Node, name: &str) -> Result<Node, xot::Error> {
    let id = xot.add_name_ns(name, namespace(xot, parent));
    let child = xot.new_element(id);
    xot.append(parent, child).map(|()| child)
}

fn namespace(xot: &Xot, node: Node) -> xot::NamespaceId { xot.node_name(node).map_or_else(|| xot.no_namespace(), |name| xot.namespace_for_name(name)) }

fn ancestor(xot: &mut Xot, node: Node, names: &[&str]) -> Result<Node, xot::Error> {
    names.iter().try_fold(node, |parent, &name| {
        let found = named(xot, parent, name).next();
        found.map_or_else(|| appended(xot, parent, name), Ok)
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use codec;
