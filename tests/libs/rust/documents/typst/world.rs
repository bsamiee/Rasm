use core::assert_matches;
use std::collections::{HashMap, HashSet};
use std::io::{self, Read as _};

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use jiff::ZonedDateTime;
use rasm_typst::{Files, HttpDownloader, Project, Root, TypesetError, fonts};
use rstest::rstest;
use typst::diag::{FileError, PackageError};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::syntax::package::{PackageSpec, PackageVersion};
use typst::syntax::{RootedPath, VirtualPath, VirtualRoot};
use typst::text::FontStyle;
use typst::{Features, World as _};
use typst_kit::downloader::Downloader as _;
use typst_kit::files::{FileLoader as _, FsRoot};
use typst_kit::packages::{FsPackages, SystemPackages, UniversePackages};
use validated::Validated;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use crate::fixture::{Failure, file_id, fonts_store};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn fonts_load_both_faces_in_a_ttc_collection() -> Result<(), Failure> {
    let collection = Bytes::new(include_bytes!("fixtures/Cousine-test-collection.ttc").to_vec());
    let loaded = fonts(vec![collection]).ok().map_err(Failure::Errors)?;
    assert_eq!(loaded.into_iter().map(|(_, info)| (info.family, info.variant.style)).collect::<Vec<_>>(), vec![("Cousine".to_owned(), FontStyle::Normal), ("Cousine".to_owned(), FontStyle::Italic)]);
    Ok(())
}

#[test]
fn corrupt_font_buffers_accumulate_indexed_failures() -> Result<(), Failure> {
    let (font, _) = typst_kit::fonts::embedded().next().ok_or(Failure::Missing("embedded font"))?;
    let mixed = vec![font.data().clone(), Bytes::new(b"not-a-font".to_vec()), Bytes::new(b"also-bad".to_vec())];
    assert_matches!(
        fonts(mixed),
        Validated::Fail(errors) if errors.len().get() == 2
            && errors.iter().any(|error| matches!(error, TypesetError::Font { index: 1, face: 0, .. }))
            && errors.iter().any(|error| matches!(error, TypesetError::Font { index: 2, face: 0, .. }))
    );
    Ok(())
}

#[test]
fn files_obeys_overlay_diagram_disk_precedence() -> Result<(), Failure> {
    let temp = crate::fixture::tempdir()?;
    let folder = temp.path();
    fs_err::write(folder.join("doc.typ"), "from-disk")?;
    fs_err::write(folder.join("only_disk.typ"), "disk-only")?;
    fs_err::write(folder.join("diag.svg"), "disk-diagram")?;
    let dir = Dir::open_ambient_dir(folder, ambient_authority())?;
    let fs_root = FsRoot::new(folder.to_path_buf());
    let doc_id = file_id("doc.typ")?;
    let disk_id = file_id("only_disk.typ")?;
    let diag_id = file_id("diag.svg")?;

    let files = Files {
        root: Some(Root { path: fs_root, directory: dir }),
        overlay: HashMap::from([(doc_id, Bytes::from_string("from-overlay"))]),
        diagrams: HashMap::from([(doc_id, Bytes::from_string("from-diagrams")), (diag_id, Bytes::from_string("<svg/>"))]),
        ..Files::default()
    };

    assert_eq!(files.load(doc_id).map(|bytes| bytes.as_slice().to_vec()), Ok(b"from-overlay".to_vec()));
    assert_eq!(files.resolve(doc_id), Ok(None), "memory file resolves to None");
    assert_eq!(files.load(diag_id).map(|bytes| bytes.as_slice().to_vec()), Ok(b"<svg/>".to_vec()));
    assert_eq!(files.load(disk_id).map(|bytes| bytes.as_slice().to_vec()), Ok(b"disk-only".to_vec()));
    assert_matches!(files.resolve(disk_id), Ok(Some(resolved)) if resolved.ends_with("only_disk.typ"));

    Ok(())
}

#[test]
fn files_refuses_existing_local_package_when_not_locked() -> Result<(), Failure> {
    let folder = crate::fixture::tempdir()?;
    let location = folder.path().join("local/unlisted/0.1.0");
    fs_err::create_dir_all(&location)?;
    fs_err::write(location.join("lib.typ"), "Available")?;
    let blocked_spec = PackageSpec { namespace: "local".into(), name: "unlisted".into(), version: PackageVersion { major: 0, minor: 1, patch: 0 } };
    let packages = SystemPackages::from_parts(Some(FsPackages::new(folder.path())), None, UniversePackages::with_url(HttpDownloader(reqwest::blocking::Client::new()), "http://127.0.0.1:1"));
    let pkg_id = RootedPath::new(VirtualRoot::Package(blocked_spec.clone()), VirtualPath::new("lib.typ")?).intern();
    let files = Files { packages: Some(packages), locked: Some(HashSet::new()), ..Files::default() };
    assert_matches!(files.load(pkg_id), Err(FileError::Package(PackageError::NotFound(spec))) if spec == blocked_spec);
    let allowed = Files { locked: Some(HashSet::from([blocked_spec])), ..files };
    assert_eq!(allowed.load(pkg_id)?.as_slice(), b"Available");
    Ok(())
}

#[cfg(unix)]
#[test]
fn project_root_does_not_read_through_symlink_to_parent() -> Result<(), Failure> {
    let folder = crate::fixture::tempdir()?;
    let base = folder.path().join("root");
    fs_err::create_dir_all(&base)?;
    fs_err::write(folder.path().join("neighbor.typ"), "outside project")?;
    fs_err::os::unix::fs::symlink("../neighbor.typ", base.join("linked.typ"))?;
    let directory = Dir::open_ambient_dir(&base, ambient_authority())?;
    let files = Files { root: Some(Root { path: FsRoot::new(base), directory }), ..Files::default() };
    let id = file_id("linked.typ")?;
    assert_matches!(files.load(id), Err(FileError::AccessDenied));
    assert_matches!(files.resolve(id), Err(FileError::AccessDenied));
    Ok(())
}

#[rstest]
#[case::local_date(None, Datetime::from_ymd(2026, 6, 15))]
#[case::utc_previous_day(Some(Duration::construct(0, 0, 0, 0, 0)), Datetime::from_ymd(2026, 6, 14))]
#[case::rollover_next_day(Some(Duration::construct(0, 0, 28, 0, 0)), Datetime::from_ymd(2026, 6, 16))]
#[case::rollover_prev_day(Some(Duration::construct(0, 0, -25, 0, 0)), Datetime::from_ymd(2026, 6, 13))]
#[case::overflow_offset_refused(Some(Duration::construct(i64::MAX, 0, 0, 0, 0)), None)]
fn project_today_handles_timezone_rollover_and_refuses_overflowing_offsets(#[case] offset: Option<Duration>, #[case] want: Option<Datetime>) -> Result<(), Failure> {
    let now: ZonedDateTime = "2026-06-15T00:30:00+02:00[Europe/Berlin]".parse()?;
    let project = Project::new(&HashMap::<String, String>::new(), Features::default(), fonts_store(), Files::default(), VirtualPath::new("main.typ")?, now)?;
    assert_eq!(project.today(offset), want);
    Ok(())
}

#[tokio::test]
async fn http_downloader_streams_body_and_maps_http_status_to_io_error_kind() -> Result<(), Failure> {
    let server = MockServer::start().await;
    Mock::given(method("GET")).and(path("/ok.tar.gz")).respond_with(ResponseTemplate::new(200).set_body_bytes(b"payload-bytes".to_vec())).mount(&server).await;
    Mock::given(method("GET")).and(path("/missing")).respond_with(ResponseTemplate::new(404)).mount(&server).await;
    Mock::given(method("GET")).and(path("/boom")).respond_with(ResponseTemplate::new(500)).mount(&server).await;

    let base = server.uri();
    tokio::task::spawn_blocking(move || -> Result<(), Failure> {
        let downloader = HttpDownloader(reqwest::blocking::Client::new());
        let (length, mut reader) = downloader.stream(&(), &format!("{base}/ok.tar.gz"))?;
        let mut body = Vec::new();
        let _read = reader.read_to_end(&mut body)?;
        assert_eq!(length, Some(13));
        assert_eq!(body, b"payload-bytes");

        let not_found = downloader.stream(&(), &format!("{base}/missing")).err();
        assert_matches!(not_found, Some(error) if error.kind() == io::ErrorKind::NotFound);

        let server_error = downloader.stream(&(), &format!("{base}/boom")).err();
        assert_matches!(server_error, Some(error) if error.kind() == io::ErrorKind::Other);
        Ok(())
    })
    .await
    .map_err(|error| io::Error::other(error.to_string()))??;

    Ok(())
}
