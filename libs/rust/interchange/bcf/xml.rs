use core::cell::RefCell;
use core::hash::Hash;
use core::iter;
use std::borrow::Cow;
use std::collections::HashSet;

use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth};
use jiff::fmt::temporal::Pieces;
use jiff::{Timestamp, civil};
use newtype_uuid::{GenericUuid as _, TypedUuid, TypedUuidKind};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use sha2::digest::Output;
use sha2::{Digest as _, Sha256};
use typed_path::Utf8UnixPath;
use uuid::Uuid;
use validated::Validated;
use xot::output::xml::{Declaration, Parameters};
use xot::{Node, Xot};
use zip::CompressionMethod;
use zip::result::ZipError;

use crate::issues::PROJECT_INFO;
use crate::{BcfError, Collision, Constraint, Document, Guid, Text};

// --- [COMPOSITION] ---------------------------------------------------------------------

mod legacy;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const GUID: &str = "Guid";

// --- [TYPES] ---------------------------------------------------------------------------

// --- [VALUES]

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

impl Codec for () {
    fn read(_: &Reader<'_>, _: Node) -> Validated<Self, BcfError> { Validated::Good(()) }

    fn write(&self, _: &mut Writer<'_>, _: Node) -> Result<(), BcfError> { Ok(()) }
}

pub(crate) trait Occurs: Sized {
    type Item;
    fn collect(items: impl Iterator<Item = Validated<Self::Item, BcfError>>) -> Validated<Option<Self>, BcfError>;
    fn items(&self) -> impl Iterator<Item = &Self::Item>;
}

impl<T> Occurs for T
where T: Codec
{
    type Item = Self;

    fn collect(items: impl Iterator<Item = Validated<Self, BcfError>>) -> Validated<Option<Self>, BcfError> { <Option<Self> as Occurs>::collect(items).map(Option::flatten) }

    fn items(&self) -> impl Iterator<Item = &Self> { iter::once(self) }
}

impl<T> Occurs for Option<T>
where T: Codec
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Validated<T, BcfError>>) -> Validated<Option<Self>, BcfError> {
        items.map(|item| item.map(Some)).reduce(|first, item| first.map2(item, Self::or)).unwrap_or(Validated::Good(None)).map(Some)
    }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for Vec<T>
where T: Codec
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Validated<T, BcfError>>) -> Validated<Option<Self>, BcfError> { items.collect::<Validated<Self, _>>().map(Some) }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for NEVec<T>
where T: Codec
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Validated<T, BcfError>>) -> Validated<Option<Self>, BcfError> { items.collect::<Validated<Vec<_>, _>>().map(Self::try_from_vec) }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

impl<T> Occurs for IndexSet<T>
where T: Codec + Hash + Eq
{
    type Item = T;

    fn collect(items: impl Iterator<Item = Validated<T, BcfError>>) -> Validated<Option<Self>, BcfError> { items.collect::<Validated<Self, _>>().map(Some) }

    fn items(&self) -> impl Iterator<Item = &T> { self.iter() }
}

// --- [RECORDS]

pub(crate) trait Keyed<K>: Sized {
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

pub(crate) struct Reader<'xml> {
    pub(crate) xot: &'xml Xot,
    pub(crate) entry: &'xml str,
    pub(crate) open: &'xml (dyn Fn(&str) -> Result<Box<[u8]>, ZipError> + 'xml),
    pub(crate) upgrade: Option<&'xml RefCell<IndexMap<TypedUuid<Document>, Document>>>,
}

impl Reader<'_> {
    pub(crate) fn text(&self, node: Node) -> Cow<'_, str> { self.xot.text_content_str(node).map_or_else(|| Cow::Owned(self.xot.string_value(node)), Cow::Borrowed) }

    pub(crate) fn local_name(&self, node: Node) -> Result<&str, BcfError> {
        self.xot.node_name(node).map(|name| self.xot.local_name_str(name)).ok_or_else(|| BcfError::Xml { entry: self.entry.into(), source: xot::Error::NotElement(node) })
    }

    pub(crate) fn refused(&self, element: &str, text: Option<&str>) -> BcfError { BcfError::Element { entry: self.entry.into(), element: element.into(), text: text.map(Into::into) } }

    fn malformed(&self, element: &str) -> impl FnOnce(BcfError) -> BcfError { move |source| BcfError::Content { entry: self.entry.into(), element: element.into(), source: Box::new(source) } }

    fn occurs<T>(&self, items: Validated<Option<T>, BcfError>, element: &str) -> Validated<T, BcfError> {
        match items {
            Validated::Good(Some(value)) => Validated::Good(value),
            Validated::Good(None) => Validated::fail(self.refused(element, None)),
            Validated::Fail(errors) => Validated::Fail(errors),
        }
    }

    pub(crate) fn element<T>(&self, node: Node, ancestors: &[&'static str], element: &'static str) -> Validated<T, BcfError>
    where T: Occurs<Item: Codec> {
        self.occurs(
            T::collect(
                elements(self.xot, node, ancestors).flat_map(|ancestor| named(self.xot, ancestor, element)).filter(|&child| T::Item::present(self.xot, child)).map(|child| T::Item::read(self, child)),
            ),
            element,
        )
    }

    pub(crate) fn attribute<T>(&self, node: Node, ancestors: &[&'static str], attribute: &'static str) -> Validated<T, BcfError>
    where T: Occurs<Item: Simple> {
        let xot = self.xot;
        self.occurs(
            T::collect(
                xot.name(attribute)
                    .into_iter()
                    .flat_map(|name| elements(xot, node, ancestors).filter_map(move |ancestor| xot.get_attribute(ancestor, name)))
                    .map(str::trim)
                    .filter(|text| !text.is_empty())
                    .map(|text| Validated::from(T::Item::decode(text).map_err(self.malformed(attribute)))),
            ),
            attribute,
        )
    }

    pub(crate) fn keyed<K, V>(&self, node: Node, ancestors: &[&'static str], element: &'static str, index: Option<&'static str>) -> Validated<IndexMap<TypedUuid<K>, V>, BcfError>
    where
        K: TypedUuidKind,
        TypedUuid<K>: Into<Guid>,
        V: Keyed<TypedUuid<K>>,
    {
        let entries = elements(self.xot, node, ancestors)
            .flat_map(|ancestor| named(self.xot, ancestor, element))
            .map(|child| {
                self.attribute::<TypedUuid<K>>(child, &[], GUID).ok().map_or_else(Validated::Fail, |key| {
                    index.map_or(Validated::Good(None), |rank| self.element::<Option<i32>>(child, &[], rank)).map2(V::read_keyed(self, child, key), |rank, value| (key, (rank, value)))
                })
            })
            .collect::<Validated<Vec<_>, _>>();
        entries.ok().map_or_else(Validated::Fail, |entries| unique(self.entry, entries)).map(|ranked| {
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
        self.keyed::<K, ()>(node, ancestors, element, None).map(|held| held.into_keys().collect())
    }

    pub(crate) fn file(&self, name: &str) -> Result<Box<[u8]>, BcfError> {
        let entry = resolve(self.entry, name)?;
        (self.open)(&entry).map_err(archive_error(&entry))
    }
}

pub(crate) struct Writer<'xml> {
    pub(crate) xot: &'xml mut Xot,
    pub(crate) entry: &'xml str,
    pub(crate) store: &'xml (dyn Fn(&str, &[u8], Output<Sha256>, CompressionMethod) -> Result<(), BcfError> + 'xml),
}

impl<'xml> Writer<'xml> {
    pub(crate) fn xml(&self) -> impl Fn(xot::Error) -> BcfError + use<'xml> {
        let entry = self.entry;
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

    pub(crate) fn keyed<'entries, K, V>(
        &mut self,
        node: Node,
        ancestors: &[&'static str],
        element: &'static str,
        index: Option<&'static str>,
        entries: impl IntoIterator<Item = (&'entries TypedUuid<K>, &'entries V)>,
    ) -> Result<(), BcfError>
    where
        K: TypedUuidKind,
        V: Keyed<TypedUuid<K>> + 'entries,
    {
        self.children(node, ancestors, element, iter::zip(0_i32.., entries), |writer, child, (position, (&key, value))| {
            writer.attribute(child, &[], GUID, &key)?;
            value.write_keyed(key, writer, child)?;
            index.map_or(Ok(()), |rank| writer.element(child, &[], rank, &position))
        })
    }

    pub(crate) fn set<K>(&mut self, node: Node, ancestors: &[&'static str], element: &'static str, keys: &IndexSet<TypedUuid<K>>) -> Result<(), BcfError>
    where K: TypedUuidKind {
        self.keyed(node, ancestors, element, None, keys.iter().map(|key| (key, &())))
    }

    pub(crate) fn file(&self, name: &str, content: &[u8], method: CompressionMethod) -> Result<(), BcfError> { (self.store)(&resolve(self.entry, name)?, content, Sha256::digest(content), method) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENTRIES]

pub(crate) fn required<T>(found: Validated<Option<T>, BcfError>, entry: &str) -> Validated<T, BcfError> {
    found.ok().map_or_else(Validated::Fail, |held| held.map_or_else(|| Validated::fail(archive_error(entry)(ZipError::FileNotFound)), Validated::Good))
}

pub(crate) fn sides<L, R>(reader: &Reader<'_>, left_found: Validated<Option<L>, BcfError>, right_found: Validated<Option<R>, BcfError>, element: &str) -> Validated<EitherOrBoth<L, R>, BcfError> {
    match left_found.map2(right_found, |left, right| (left, right)) {
        Validated::Good((Some(left), Some(right))) => Validated::Good(EitherOrBoth::Both(left, right)),
        Validated::Good((Some(left), None)) => Validated::Good(EitherOrBoth::Left(left)),
        Validated::Good((None, Some(right))) => Validated::Good(EitherOrBoth::Right(right)),
        Validated::Good((None, None)) => Validated::fail(reader.refused(element, None)),
        Validated::Fail(failures) => Validated::Fail(failures),
    }
}

pub(crate) fn document<T>(
    open: &(dyn Fn(&str) -> Result<Box<[u8]>, ZipError> + '_),
    upgrade: Option<&RefCell<IndexMap<TypedUuid<Document>, Document>>>,
    (entry, root): (&str, &'static str),
    read: impl FnOnce(&Reader<'_>, Node) -> Validated<T, BcfError>,
) -> Validated<Option<T>, BcfError> {
    match open(entry) {
        Err(ZipError::FileNotFound) => Validated::Good(None),
        Err(source) => Validated::fail(archive_error(entry)(source)),
        Ok(bytes) => {
            let mut xot = Xot::new();
            let parsed = try bikeshed Result<Node, BcfError> {
                let document = xot.parse_bytes(&bytes).map_err(|source| BcfError::Xml { entry: entry.into(), source: source.into() })?;
                let element = xot.document_element(document).map_err(|source| BcfError::Xml { entry: entry.into(), source })?;
                let expected = xot.node_name(element).is_some_and(|name| {
                    let found = xot.local_name_str(name);
                    found == root || upgrade.is_some() && root == PROJECT_INFO.1 && found == "ProjectExtension"
                });
                expected.ok_or_else(|| BcfError::Element { entry: entry.into(), element: root.into(), text: None })?;
                upgrade.map(|held| legacy::convert(&mut xot, element, entry, open, held)).transpose()?;
                element
            };
            let reader = Reader { xot: &xot, entry, open, upgrade };
            parsed.map_or_else(Validated::fail, |element| read(&reader, element).map(Some))
        }
    }
}

pub(crate) fn stored(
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

pub(crate) fn resolve(entry: &str, name: &str) -> Result<String, BcfError> { normalized(Utf8UnixPath::new(entry).with_file_name(&*unix_spelling(name)).as_str()) }

pub(crate) fn normalized(name: &str) -> Result<String, BcfError> {
    Utf8UnixPath::new("").join_checked(&*unix_spelling(name)).map(|path| path.normalize().into_string()).map_err(|source| BcfError::Path { entry: name.into(), source })
}

fn unix_spelling(name: &str) -> Cow<'_, str> { name.find('\\').map_or(Cow::Borrowed(name), |_| Cow::Owned(name.replace('\\', "/"))) }

pub(crate) fn unique<K, V>(entry: &str, entries: Vec<(TypedUuid<K>, V)>) -> Validated<IndexMap<TypedUuid<K>, V>, BcfError>
where
    K: TypedUuidKind,
    TypedUuid<K>: Into<Guid>,
{
    let mut index = IndexMap::with_capacity(entries.len());
    let mut repeated = HashSet::new();
    let errors = entries
        .into_iter()
        .filter_map(|(key, value)| match index.entry(key) {
            indexmap::map::Entry::Occupied(_) => repeated.insert(key).then(|| BcfError::Duplicate { entry: entry.into(), collision: Collision::Guid(key.into()) }),
            indexmap::map::Entry::Vacant(vacant) => {
                vacant.insert(value);
                None
            }
        })
        .try_into_nonempty_iter()
        .map(NonEmptyIterator::collect::<NEVec<_>>);
    errors.map_or_else(|| Validated::Good(index), Validated::Fail)
}

pub(crate) fn archive_error(entry: &str) -> impl Fn(ZipError) -> BcfError { move |source| BcfError::Archive { entry: entry.into(), source } }

// --- [TREES]

pub(crate) fn holds_text(xot: &Xot, node: Node) -> bool {
    xot.text_content_str(node).map_or_else(|| xot.descendants(node).filter_map(|child| xot.text_str(child)).any(|text| !text.trim().is_empty()), |text| !text.trim().is_empty())
}

pub(crate) fn named(xot: &Xot, node: Node, name: &str) -> impl Iterator<Item = Node> {
    xot.children(node).filter(move |&child| xot.element(child).is_some_and(|element| xot.local_name_str(element.name()) == name))
}

fn elements(xot: &Xot, node: Node, ancestors: &[&str]) -> impl Iterator<Item = Node> + use<> {
    ancestors.iter().fold(Either::Left(iter::once(node)), |parent, name| Either::Right(parent.flat_map(|ancestor| named(xot, ancestor, name)).collect::<Vec<_>>().into_iter()))
}

fn appended(xot: &mut Xot, parent: Node, name: &str) -> Result<Node, xot::Error> {
    let id = xot.add_name(name);
    let child = xot.new_element(id);
    xot.append(parent, child).map(|()| child)
}

fn ancestor(xot: &mut Xot, node: Node, names: &[&str]) -> Result<Node, xot::Error> {
    names.iter().try_fold(node, |parent, &name| {
        let found = named(xot, parent, name).next();
        found.map_or_else(|| appended(xot, parent, name), Ok)
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use codec;
