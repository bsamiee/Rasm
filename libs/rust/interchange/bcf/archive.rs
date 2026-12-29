use core::cell::{RefCell, RefMut};
use std::borrow::Cow;
use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::io::{Read, Seek, Write};

use indexmap::IndexMap;
use nonempty_collections::NEVec;
use sha2::digest::Output;
use sha2::{Digest as _, Sha256};
use typed_path::{CheckedPathError, Utf8UnixPath, Utf8UnixPathBuf};
use validated::Validated;
use xot::output::xml::{Declaration, Parameters};
use xot::{Node, Xot};
use zip::result::ZipError;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZIP64_BYTES_THR, ZipArchive, ZipWriter};

use crate::{BcfError, Collision};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const CENTRAL_DIRECTORY: &str = "central directory";

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CONTRACTS]

pub(crate) trait ReadEntry {
    fn read(&self, entry: &Utf8UnixPath) -> Result<Box<[u8]>, ZipError>;
    fn xml_bytes(&self, entry: &Utf8UnixPath) -> Result<RefMut<'_, [u8]>, ZipError>;
}

pub(crate) trait WriteEntry {
    fn store(&mut self, path: &Utf8UnixPath, contents: EntryContents<'_>) -> Result<(), BcfError>;
}

// --- [READING]

pub(crate) struct ArchiveReader<R> {
    zip: RefCell<ZipArchive<R>>,
    xml: RefCell<Vec<u8>>,
    entries: IndexMap<String, Option<usize>>,
}

impl<R: Read + Seek> ArchiveReader<R> {
    pub(crate) fn new(stream: R) -> Result<Self, NEVec<BcfError>> {
        let error = archive_error(CENTRAL_DIRECTORY);
        let zip = ZipArchive::new(stream).map_err(&error)?;
        (!zip.has_duplicate_names()).ok_or_else(|| BcfError::Duplicate { entry: CENTRAL_DIRECTORY.into(), collision: Collision::Name })?;
        let mut entries = IndexMap::with_capacity(zip.len());
        (0..zip.len())
            .map(|index| {
                let entry = zip.by_index_data(index).map_err(&error)?;
                let name = entry.name().map_err(&error)?;
                let mut path = normalized(&unix_spelling(&name)).map_err(|source| BcfError::Path { entry: name.as_ref().into(), source })?.into_string();
                path.make_ascii_lowercase();
                match entries.entry(path) {
                    indexmap::map::Entry::Occupied(held) => Err(BcfError::Duplicate { entry: held.key().as_str().into(), collision: Collision::Name }),
                    indexmap::map::Entry::Vacant(held) => {
                        held.insert((!entry.is_dir()).then_some(index));
                        Ok(())
                    }
                }
            })
            .collect::<Validated<(), _>>()
            .ok()?;
        Ok(Self { zip: RefCell::new(zip), xml: RefCell::default(), entries })
    }

    pub(crate) fn files(&self) -> impl Iterator<Item = &Utf8UnixPath> { self.entries.iter().filter_map(|(name, index)| index.map(|_| Utf8UnixPath::new(name))) }

    fn read_into(&self, entry: &Utf8UnixPath, content: &mut Vec<u8>) -> Result<(), ZipError> {
        let spelling = entry.as_str();
        let name = match spelling.bytes().find(u8::is_ascii_uppercase) {
            Some(_) => Cow::Owned(spelling.to_ascii_lowercase()),
            None => Cow::Borrowed(spelling),
        };
        let index = self.entries.get(name.as_ref()).copied().flatten().ok_or(ZipError::FileNotFound)?;
        self.zip.borrow_mut().by_index(index)?.read_to_end(content)?;
        Ok(())
    }
}

impl<R: Read + Seek> ReadEntry for ArchiveReader<R> {
    fn read(&self, entry: &Utf8UnixPath) -> Result<Box<[u8]>, ZipError> {
        let mut content = Vec::new();
        self.read_into(entry, &mut content)?;
        Ok(content.into_boxed_slice())
    }

    fn xml_bytes(&self, entry: &Utf8UnixPath) -> Result<RefMut<'_, [u8]>, ZipError> {
        let mut bytes = self.xml.borrow_mut();
        bytes.clear();
        self.read_into(entry, &mut bytes)?;
        Ok(RefMut::map(bytes, Vec::as_mut_slice))
    }
}

// --- [WRITING]

pub(crate) enum EntryContents<'content> {
    Directory,
    Document(&'content [u8]),
    Image { bytes: &'content [u8], digest: Output<Sha256> },
    Xml { tree: &'content Xot, document: Node },
}

pub(crate) struct ArchiveWriter<W: Write + Seek> {
    zip: ZipWriter<W>,
    xml: Vec<u8>,
    written: HashMap<String, Option<Output<Sha256>>>,
}

impl<W: Write + Seek> ArchiveWriter<W> {
    pub(crate) fn new(sink: W) -> Self { Self { zip: ZipWriter::new(sink), xml: Vec::new(), written: HashMap::new() } }

    pub(crate) fn finish(self) -> Result<W, BcfError> { self.zip.finish().map_err(archive_error(CENTRAL_DIRECTORY)) }
}

impl<W: Write + Seek> WriteEntry for ArchiveWriter<W> {
    fn store(&mut self, path: &Utf8UnixPath, contents: EntryContents<'_>) -> Result<(), BcfError> {
        let entry = path.as_str();
        let file = match contents {
            EntryContents::Directory => None,
            EntryContents::Document(bytes) => Some((bytes, None, CompressionMethod::Deflated)),
            EntryContents::Image { bytes, digest } => Some((bytes, Some(digest), CompressionMethod::Stored)),
            EntryContents::Xml { tree, document } => {
                self.xml.clear();
                let parameters = Parameters { declaration: Some(Declaration { encoding: Some("UTF-8".to_owned()), standalone: None }), ..Parameters::default() };
                tree.serialize_xml_write(parameters, document, &mut self.xml).map_err(|source| BcfError::Xml { entry: entry.into(), source })?;
                Some((self.xml.as_slice(), None, CompressionMethod::Deflated))
            }
        };
        let error = archive_error(entry);
        let duplicate = |collision| BcfError::Duplicate { entry: entry.into(), collision };
        match (self.written.entry(entry.to_ascii_lowercase()), file) {
            (Entry::Occupied(written), supplied) => {
                let (previous, (content, digest, _)) = written.get().as_ref().zip(supplied).ok_or_else(|| duplicate(Collision::Name))?;
                (*previous == digest.unwrap_or_else(|| Sha256::digest(content))).ok_or_else(|| duplicate(Collision::Content))
            }
            (Entry::Vacant(vacant), None) => {
                self.zip.add_directory(entry, SimpleFileOptions::DEFAULT).map_err(error)?;
                vacant.insert(None);
                Ok(())
            }
            (Entry::Vacant(vacant), Some((content, digest, method))) => {
                let options = SimpleFileOptions::DEFAULT.name(entry.as_bytes()).compression_method(method).large_file(content.len() as u64 >= ZIP64_BYTES_THR);
                self.zip.start_file_with_options(options).map_err(&error)?;
                self.zip.write_all(content).map_err(|source| error(source.into()))?;
                vacant.insert(Some(digest.unwrap_or_else(|| Sha256::digest(content))));
                Ok(())
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn archive_error(entry: &str) -> impl Fn(ZipError) -> BcfError { move |source| BcfError::Archive { entry: entry.into(), source } }

pub(crate) fn resolve(entry: &Utf8UnixPath, name: &str) -> Result<Utf8UnixPathBuf, BcfError> {
    let path = entry.parent().unwrap_or_else(|| Utf8UnixPath::new("")).join(&*unix_spelling(name));
    let target = normalized(path.as_str()).map_err(|source| BcfError::Path { entry: path.as_str().into(), source })?;
    target.file_name().is_some().then_some(target).ok_or_else(|| BcfError::Path { entry: name.into(), source: CheckedPathError::InvalidFilename })
}

fn normalized(name: &str) -> Result<Utf8UnixPathBuf, CheckedPathError> { Utf8UnixPath::new("").join_checked(name).map(|path| path.normalize()) }

fn unix_spelling(name: &str) -> Cow<'_, str> { name.find('\\').map_or(Cow::Borrowed(name), |_| Cow::Owned(name.replace('\\', "/"))) }
