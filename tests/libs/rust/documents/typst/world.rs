use core::assert_matches;
use core::panic::Location;
use core::sync::atomic::{AtomicUsize, Ordering};
use std::collections::HashSet;
use std::io::{self, Read as _};
use std::sync::Arc;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use jiff::ZonedDateTime;
use rasm_typst::files::Files;
use rasm_typst::files::http::Downloader;
use rasm_typst::files::template::Template;
use rasm_typst::{Project, TypstError, fonts};
use rstest::rstest;
use typst::World as _;
use typst::diag::{FileError, PackageError};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::layout::Ratio;
use typst::syntax::package::PackageSpec;
use typst::syntax::{RootedPath, VirtualPath, VirtualRoot};
use typst::text::{Font, FontStyle};
use typst_kit::downloader::Downloader as _;
use typst_kit::files::FileLoader as _;
use typst_kit::fonts::FontSource;
use typst_layout::PagedDocument;
use validated::Validated;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use crate::errors::Failure;
use crate::fixture::{file_id, local_package, project, tempdir};

// --- [FIXTURES] ------------------------------------------------------------------------

const COLLECTION: &[u8] = include_bytes!("fixtures/Cousine-test-collection.ttc");

struct ObservedFont {
    font: Font,
    loads: Arc<AtomicUsize>,
}

impl FontSource for ObservedFont {
    fn load(&self) -> Option<Font> {
        self.loads.fetch_add(1, Ordering::Relaxed);
        Some(self.font.clone())
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [FILES]

#[test]
fn overlay_precedes_disk_and_preserves_physical_resolution() -> Result<(), Failure> {
    let temp = tempdir()?;
    let folder = temp.path();
    let dir = Dir::open_ambient_dir(folder, ambient_authority())?;
    let [doc_id, disk_id] = [("doc.typ", "from-disk"), ("only_disk.typ", "disk-only")].try_map(|(path, contents)| {
        dir.write(path, contents)?;
        file_id(path)
    })?;

    let mut project = Project::open(folder, doc_id.vpath().clone(), "2026-05-01T00:00Z[UTC]".parse()?)?;
    assert_eq!(project.file(doc_id)?.as_slice(), b"from-disk");
    project.revise_files(|files| files.overlay.extend([(doc_id, Bytes::from_string("from-overlay"))]));
    let files = &project.files.loader;
    assert_eq!(project.file(doc_id)?.as_slice(), b"from-overlay");
    assert_eq!(project.at(disk_id).main(), disk_id);

    assert_eq!(files.load(doc_id)?.as_slice(), b"from-overlay");
    assert_eq!(files.resolve(doc_id), Ok(None), "memory file resolves to None");
    assert_eq!(files.load(disk_id)?.as_slice(), b"disk-only");
    assert_matches!(files.resolve(disk_id), Ok(Some(resolved)) if resolved.ends_with("only_disk.typ"));

    Ok(())
}

#[cfg(unix)]
#[test]
fn project_root_does_not_read_through_symlink_to_parent() -> Result<(), Failure> {
    let folder = tempdir()?;
    let base = folder.path().join("root");
    fs_err::create_dir_all(&base)?;
    fs_err::write(folder.path().join("neighbor.typ"), "outside project")?;
    fs_err::os::unix::fs::symlink("../neighbor.typ", base.join("linked.typ"))?;
    let id = file_id("linked.typ")?;
    let project = Project::open(base, id.vpath().clone(), "2026-05-01T00:00Z[UTC]".parse()?)?;
    let files = &project.files.loader;
    assert_matches!(files.load(id), Err(FileError::AccessDenied));
    assert_matches!(files.resolve(id), Err(FileError::AccessDenied));
    Ok(())
}

// --- [PACKAGES]

#[test]
fn files_refuses_existing_local_package_when_not_locked() -> Result<(), Failure> {
    let folder = tempdir()?;
    let blocked_spec: PackageSpec = "@local/unlisted:0.1.0".parse()?;
    let packages = local_package(folder.path(), &blocked_spec, &[("lib.typ", b"Available")])?;
    let pkg_id = RootedPath::new(VirtualRoot::Package(blocked_spec.clone()), VirtualPath::new("lib.typ")?).intern();
    let files = Files { packages: Some(packages), locked: Some(HashSet::new()), ..Files::default() };
    assert_matches!(files.load(pkg_id), Err(FileError::Package(PackageError::NotFound(spec))) if spec == blocked_spec);
    let allowed = Files { locked: Some(HashSet::from([blocked_spec])), ..files };
    assert_eq!(allowed.load(pkg_id)?.as_slice(), b"Available");
    Ok(())
}

#[test]
fn prepared_template_keeps_package_metadata_and_instantiates_only_starter_files() -> Result<(), Failure> {
    let folder = tempdir()?;
    let spec: PackageSpec = "@local/field-notes:0.1.0".parse()?;
    let thumbnail = rasm_testing::fixtures::PNG_1X1;
    let manifest = b"[package]\nname = 'field-notes'\nversion = '0.1.0'\nentrypoint = 'lib.typ'\n\
                    [template]\npath = 'starter'\nentrypoint = 'main.typ'\nthumbnail = 'preview.png'\n[tool.catalog]\ncategory = 'survey'\n";
    let packages = local_package(folder.path(), &spec, &[
        ("typst.toml", manifest),
        ("lib.typ", b"package import"),
        ("preview.png", thumbnail),
        ("starter/main.typ", b"#include \"notes/field.typ\""),
        ("starter/notes/field.typ", b"= Field Notes"),
        ("starter/notes/plan.png", thumbnail),
    ])?;

    let package = packages.obtain(&spec)?;
    let files = Files { packages: Some(packages), ..Files::default() };
    let template = Template::open(&files, &spec)?;
    let preview = template.thumbnail()?.ok_or(Location::caller())?;
    let entries = template.files()?;
    let root = template.root.as_ref().ok_or(Location::caller())?;
    let paths = root.paths()?.collect::<Result<HashSet<_>, _>>()?;
    let expected = HashSet::from([VirtualPath::new("main.typ")?, VirtualPath::new("notes/field.typ")?, VirtualPath::new("notes/plan.png")?]);
    let category = template.manifest.tool.sections.get("catalog").and_then(|table| table.get("category")).and_then(|value| value.as_str());

    assert_eq!((category, preview.as_slice(), template.main), (Some("survey"), thumbnail, file_id("main.typ")?));
    assert_eq!(paths, expected);
    assert_eq!(entries.keys().map(|id| id.vpath().clone()).collect::<HashSet<_>>(), expected);
    assert_eq!(entries.get(&file_id("notes/plan.png")?).map(Bytes::as_slice), Some(thumbnail));
    root.directory.write("main.typ", b"Second revision")?;
    fs_err::write(package.path().join("preview.png"), b"New preview")?;
    assert!(core::ptr::eq(entries, template.files()?));
    assert_eq!(template.thumbnail()?.as_ref().map(Bytes::as_slice), Some(thumbnail));
    let main = template.main;
    assert_eq!(template.instantiate()?.get(&main).map(Bytes::as_slice), Some(&b"#include \"notes/field.typ\""[..]));
    Ok(())
}

#[tokio::test]
async fn http_downloader_streams_body_and_maps_http_status_to_io_error_kind() -> Result<(), Failure> {
    let server = MockServer::start().await;
    let body = b"payload-bytes";
    let route = |route, response| Mock::given(method("GET")).and(path(route)).respond_with(response);
    let success = route("/ok.tar.gz", ResponseTemplate::new(200).set_body_bytes(body.as_slice()));
    let missing = route("/missing", ResponseTemplate::new(404));
    let failure = route("/boom", ResponseTemplate::new(500));
    tokio::join!(success.mount(&server), missing.mount(&server), failure.mount(&server));

    let base = server.uri();
    tokio::task::spawn_blocking(move || {
        let downloader = Downloader(reqwest::blocking::Client::builder().no_proxy().build()?);
        let url = format!("{base}/ok.tar.gz");
        let (length, mut reader) = downloader.stream(&(), &url)?;
        let mut read = Vec::new();
        reader.read_to_end(&mut read)?;
        assert_eq!((length, read.as_slice()), (Some(body.len()), body.as_slice()));
        assert_eq!(downloader.download(&(), &url)?.as_slice(), body);

        let not_found = downloader.stream(&(), &format!("{base}/missing")).err();
        assert_matches!(not_found, Some(error) if error.kind() == io::ErrorKind::NotFound);

        let server_error = downloader.stream(&(), &format!("{base}/boom")).err();
        assert_matches!(server_error, Some(error) if error.kind() == io::ErrorKind::Other);
        Ok::<_, Failure>(())
    })
    .await?
}

#[cfg(unix)]
#[test]
fn a_missing_registry_socket_remains_a_network_failure() -> Result<(), Failure> {
    let folder = tempdir()?;
    let client = reqwest::blocking::Client::builder().unix_socket(folder.path().join("socket")).build()?;
    let downloader = Downloader(client);
    let spec: PackageSpec = "@preview/atlas:1.2.3".parse()?;
    let url = "http://packages.test";
    let error = downloader.stream(&spec, url).err().ok_or(Location::caller())?;
    let transport = error.get_ref().and_then(|source| source.downcast_ref::<reqwest::Error>());
    assert_eq!(error.kind(), io::ErrorKind::Other);
    assert!(transport.is_some_and(reqwest::Error::is_connect));

    let packages = typst_kit::packages::UniversePackages::with_url(downloader, url);
    assert_matches!(packages.package(&spec).err(), Some(PackageError::NetworkFailed(_)));
    Ok(())
}

// --- [FONTS]

#[test]
fn font_store_prefers_supplied_faces_and_loads_fallbacks_on_demand() -> Result<(), Failure> {
    let collection = Bytes::new(COLLECTION);
    let loaded = fonts::load([collection.clone()]).ok()?;
    let regular = loaded.first().ok_or(Location::caller())?;
    let info = regular.info();
    let loads = Arc::new(AtomicUsize::new(0));
    let source = ObservedFont { font: regular.clone(), loads: loads.clone() };
    let store = fonts::store([collection], [(source, info.clone())]).ok()?;
    let family = info.family.to_lowercase();
    let preferred = store.book().select(&family, info.variant).ok_or(Location::caller())?;
    let fallback = store.book().select_family(&family).last().ok_or(Location::caller())?;

    assert_eq!((preferred, store.font(preferred), loads.load(Ordering::Relaxed)), (0, Some(regular.clone()), 0));
    assert_eq!((fallback, store.font(fallback), store.font(fallback), loads.load(Ordering::Relaxed)), (loaded.len(), Some(regular.clone()), Some(regular.clone()), 1));
    Ok(())
}

#[test]
fn font_discovery_preserves_collection_face_identity() -> Result<(), Failure> {
    let collection = Bytes::new(COLLECTION);
    let discovered = fonts::discover([collection.clone()]).ok()?;
    assert_eq!(discovered.iter().map(|(face, info)| (face.buffer, face.index, &face.data, info.family.as_str(), info.variant.style)).collect::<Vec<_>>(), [
        (0, 0, &collection, "Cousine", FontStyle::Normal),
        (0, 1, &collection, "Cousine", FontStyle::Italic)
    ]);
    let loaded = fonts::load([collection]).ok()?;
    assert_eq!(discovered.into_iter().map(|(face, _)| face.load()).collect::<Option<Vec<_>>>(), Some(loaded));
    Ok(())
}

#[test]
fn corrupt_font_container_and_face_keep_distinct_indices() {
    let mut broken_face = COLLECTION.to_vec();
    broken_face[16..20].fill(u8::MAX);
    let mixed = [Bytes::new(COLLECTION), Bytes::new(b"not-a-font"), Bytes::new(broken_face)];
    assert_matches!(
        fonts::load(mixed),
        Validated::Fail(errors) if errors.len().get() == 2
            && errors.iter().any(|error| matches!(error, TypstError::Font { index: 1, face: None, source: Some(_) }))
            && errors.iter().any(|error| matches!(error, TypstError::Font { index: 2, face: Some(1), source: Some(_) }))
    );
}

#[test]
fn placed_runs_retain_collection_faces_transform_and_missing_glyph() -> Result<(), Failure> {
    let source = "#set text(font: \"Cousine\", fallback: false)\nAV\n#pagebreak()\n#rotate(90deg, text(style: \"italic\")[VA 🧪])";
    let mut project = project(source)?;
    project.fonts = Arc::new(fonts::store([Bytes::new(COLLECTION)], typst_kit::fonts::embedded()).ok()?);
    let document = project.compile::<PagedDocument>()?;
    let mut runs = fonts::runs(&document.output);
    let regular = runs.next().ok_or(Location::caller())?;
    let italic = runs.find(|run| run.missing().next().is_some()).ok_or(Location::caller())?;
    let missing = italic.missing().next().ok_or(Location::caller())?;

    assert_eq!((regular.page.get(), regular.text.font.index(), regular.text.text.as_str(), regular.transform.ky), (1, 0, "AV", Ratio::zero()));
    assert_eq!(regular.missing().next(), None);
    assert_eq!((italic.page.get(), italic.text.font.index(), italic.text.text.get(missing.range()), italic.transform.ky), (2, 1, Some("🧪"), Ratio::one()));
    Ok(())
}

// --- [TIME]

#[rstest]
#[case::local_date(None, Datetime::from_ymd(2026, 6, 15))]
#[case::utc_previous_day(Some(Duration::construct(0, 0, 0, 0, 0)), Datetime::from_ymd(2026, 6, 14))]
#[case::rollover_next_day(Some(Duration::construct(0, 0, 28, 0, 0)), Datetime::from_ymd(2026, 6, 16))]
#[case::rollover_prev_day(Some(Duration::construct(0, 0, -25, 0, 0)), Datetime::from_ymd(2026, 6, 13))]
#[case::overflow_offset_refused(Some(Duration::construct(i64::MAX, 0, 0, 0, 0)), None)]
fn project_today_handles_timezone_rollover_and_refuses_overflowing_offsets(#[case] offset: Option<Duration>, #[case] want: Option<Datetime>) -> Result<(), Failure> {
    let now: ZonedDateTime = "2026-06-15T00:30:00+02:00[Europe/Berlin]".parse()?;
    let project = Project::new(file_id("main.typ")?, Files::default(), now);
    assert_eq!(project.today(offset), want);
    Ok(())
}
