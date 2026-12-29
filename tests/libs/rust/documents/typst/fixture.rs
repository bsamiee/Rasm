use core::any::Any;
use core::panic::Location;
use std::io::{self, Read};
use std::path::Path;

use jiff::ZonedDateTime;
use jiff::civil::datetime;
use jiff::tz::{TimeZone, offset};
use rasm_typst::files::{Cache, Files, Storage, project_id};
use rasm_typst::{Project, Sources, TypstError, fonts};
use rayon::iter::{ParallelIterator, walk_tree_prefix};
use typst::diag::{PackageError, eco_format};
use typst::foundations::Bytes;
use typst::layout::{Frame, FrameItem};
use typst::syntax::package::PackageSpec;
use typst::syntax::{FileId, VirtualPath};
use typst::{Features, Library, LibraryExt as _};
use typst_kit::downloader::Downloader;
use typst_kit::packages::{FsPackages, SystemPackages, UniversePackages};
use typst_layout::{Page, PagedDocument};

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn project(source: impl AsRef<str> + Send + Sync + 'static) -> Result<Project, Failure> { Ok(Project::from_source(VirtualPath::new("main.typ")?, source, clock()?)) }

pub(super) fn project_at(path: &str, source: impl AsRef<str> + Send + Sync + 'static, features: Features) -> Result<Project, Failure> {
    let main = file_id(path)?;
    let files = Files { overlay: [(main, Bytes::from_string(source))].into(), ..Files::default() };
    Ok(Project::from_library(Library::builder().with_features(features).build(), fonts::embedded(), Cache::new(files), main, clock()?))
}

#[track_caller]
pub(super) fn failed_world(project: &Project<impl Storage>) -> Result<Box<Project<Sources>>, Failure> {
    match project.compile::<PagedDocument>() {
        Err(TypstError::Diagnostics { world: Some(world), .. }) => Ok(world),
        Err(error) => Err(error.into()),
        Ok(_) => Err(Failure::from(Location::caller())),
    }
}

pub(super) fn frames(page: &Page) -> impl ParallelIterator<Item = &Frame> {
    walk_tree_prefix(&page.frame, |frame| {
        frame.items().filter_map(|(_, item)| match item {
            FrameItem::Group(group) => Some(&group.frame),
            _ => None,
        })
    })
}

pub(super) fn file_id(text: &str) -> Result<FileId, Failure> { Ok(project_id(VirtualPath::new(text)?)) }

fn clock() -> Result<ZonedDateTime, jiff::Error> { const { datetime(2026, 6, 15, 14, 30, 0, 0) }.to_zoned_datetime(TimeZone::fixed(offset(2))) }

struct Offline;

impl Downloader for Offline {
    fn stream(&self, _: &dyn Any, _: &str) -> io::Result<(Option<usize>, Box<dyn Read>)> { Err(io::ErrorKind::NotConnected.into()) }
}

pub(super) fn local_package(folder: &Path, spec: &PackageSpec, entries: &[(&str, &[u8])]) -> Result<SystemPackages, Failure> {
    let data = FsPackages::new(folder);
    data.store(spec, |root| {
        entries
            .iter()
            .try_for_each(|(name, bytes)| {
                let target = root.join(name);
                target.parent().map(fs_err::create_dir_all).transpose()?;
                fs_err::write(target, bytes)
            })
            .map_err(|error| PackageError::Other(Some(eco_format!("{error}"))))
    })?;
    Ok(local_packages(Some(data)))
}

pub(super) fn local_packages(data: Option<FsPackages>) -> SystemPackages { SystemPackages::from_parts(data, None, UniversePackages::new(Offline)) }

pub(super) fn tempdir() -> io::Result<tempfile::TempDir> { tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")) }
