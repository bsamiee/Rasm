use core::cell::RefCell;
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
use zip::result::ZipError;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZIP64_BYTES_THR, ZipArchive, ZipWriter};

use crate::{BcfError, Collision};

pub(crate) const CENTRAL_DIRECTORY: &str = "central directory";

pub(crate) struct ArchiveReader<R> {
    zip: RefCell<ZipArchive<R>>,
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
                let path = normalized(&entry.name().map_err(&error)?)?;
                match entries.entry(path.as_str().to_ascii_lowercase()) {
                    indexmap::map::Entry::Occupied(held) => Err(BcfError::Duplicate { entry: held.key().as_str().into(), collision: Collision::Name }),
                    indexmap::map::Entry::Vacant(held) => {
                        held.insert((!entry.is_dir()).then_some(index));
                        Ok(())
                    }
                }
            })
            .collect::<Validated<(), _>>()
            .ok()?;
        Ok(Self { zip: RefCell::new(zip), entries })
    }

    pub(crate) fn files(&self) -> impl Iterator<Item = &str> { self.entries.iter().filter_map(|(name, index)| index.map(|_| name.as_str())) }
}

pub(crate) trait ReadEntry {
    fn read(&self, entry: &Utf8UnixPath) -> Result<Box<[u8]>, ZipError>;
}

impl<R: Read + Seek> ReadEntry for ArchiveReader<R> {
    fn read(&self, entry: &Utf8UnixPath) -> Result<Box<[u8]>, ZipError> {
        let name = entry.as_str();
        let folded = name.as_bytes().iter().any(u8::is_ascii_uppercase).then(|| name.to_ascii_lowercase());
        let index = self.entries.get(folded.as_deref().unwrap_or(name)).copied().flatten().ok_or(ZipError::FileNotFound)?;
        let mut content = Vec::new();
        self.zip.borrow_mut().by_index(index)?.read_to_end(&mut content)?;
        Ok(content.into_boxed_slice())
    }
}

pub(crate) struct ArchiveWriter<W: Write + Seek> {
    zip: ZipWriter<W>,
    written: HashMap<String, Option<Output<Sha256>>>,
}

impl<W: Write + Seek> ArchiveWriter<W> {
    pub(crate) fn new(sink: W) -> Self { Self { zip: ZipWriter::new(sink), written: HashMap::new() } }

    pub(crate) fn directory(&mut self, folder: &str) -> Result<(), BcfError> {
        match self.written.entry(folder.to_ascii_lowercase()) {
            Entry::Occupied(_) => Err(BcfError::Duplicate { entry: folder.into(), collision: Collision::Name }),
            Entry::Vacant(vacant) => {
                self.zip.add_directory(folder, SimpleFileOptions::DEFAULT).map_err(archive_error(folder))?;
                vacant.insert(None);
                Ok(())
            }
        }
    }

    pub(crate) fn finish(self) -> Result<W, BcfError> { self.zip.finish().map_err(archive_error(CENTRAL_DIRECTORY)) }
}

pub(crate) trait WriteEntry {
    fn store(&mut self, path: &Utf8UnixPath, content: &[u8], digest: Option<Output<Sha256>>, method: CompressionMethod) -> Result<(), BcfError>;
}

impl<W: Write + Seek> WriteEntry for ArchiveWriter<W> {
    fn store(&mut self, path: &Utf8UnixPath, content: &[u8], digest: Option<Output<Sha256>>, method: CompressionMethod) -> Result<(), BcfError> {
        let entry = path.as_str();
        let digest = Some(digest.unwrap_or_else(|| Sha256::digest(content)));
        match self.written.entry(entry.to_ascii_lowercase()) {
            Entry::Occupied(previous) if previous.get() == &digest => Ok(()),
            Entry::Occupied(previous) if previous.get().is_none() => Err(BcfError::Duplicate { entry: entry.into(), collision: Collision::Name }),
            Entry::Occupied(_) => Err(BcfError::Duplicate { entry: entry.into(), collision: Collision::Content }),
            Entry::Vacant(vacant) => {
                let options = SimpleFileOptions::DEFAULT.compression_method(method).large_file(content.len() as u64 >= ZIP64_BYTES_THR);
                self.zip.start_file(entry, options).map_err(archive_error(entry))?;
                self.zip.write_all(content).map_err(|source| archive_error(entry)(source.into()))?;
                vacant.insert(digest);
                Ok(())
            }
        }
    }
}

pub(crate) fn resolve(entry: &Utf8UnixPath, name: &str) -> Result<Utf8UnixPathBuf, BcfError> {
    let target = normalized(entry.with_file_name(&*unix_spelling(name)).as_str())?;
    target.file_name().is_some().then_some(target).ok_or_else(|| BcfError::Path { entry: name.into(), source: CheckedPathError::InvalidFilename })
}

fn normalized(name: &str) -> Result<Utf8UnixPathBuf, BcfError> {
    Utf8UnixPath::new("").join_checked(&*unix_spelling(name)).map(|path| path.normalize()).map_err(|source| BcfError::Path { entry: name.into(), source })
}

fn unix_spelling(name: &str) -> Cow<'_, str> { name.find('\\').map_or(Cow::Borrowed(name), |_| Cow::Owned(name.replace('\\', "/"))) }

pub(crate) fn archive_error(entry: &str) -> impl Fn(ZipError) -> BcfError { move |source| BcfError::Archive { entry: entry.into(), source } }
