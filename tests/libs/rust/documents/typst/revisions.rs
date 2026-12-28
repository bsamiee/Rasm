use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;

use rasm_typst::export::raster::Raster;
use rasm_typst::layout::ink_bounds;
use rasm_typst::{Change, FileChange, TypstError};
use tiny_skia::IntRect;
use typst::World as _;
use typst::diag::FileError;
use typst::foundations::Bytes;
use typst::introspection::PagedPosition;
use typst::layout::{Abs, Point, Rect};
use typst_layout::PagedDocument;
use typst_render::RenderOptions;

use crate::errors::Failure;
use crate::fixture::{file_id, project};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn refreshing_a_character_with_the_same_utf8_suffix_updates_both_include_and_read() -> Result<(), Failure> {
    let mut editor = project("#include \"name.typ\"\n#metadata(read(\"name.typ\")) <name>")?.into_editor();
    let name = file_id("name.typ")?;
    let versions = ["É", "ĉ"];
    let [before, after] = versions.try_map(|text| {
        editor.revise_files(|files| files.overlay.extend([(name, Bytes::from_string(text))]));
        editor.compile::<PagedDocument>()
    })?;
    assert_eq!(before.world.files.changed(name, &after.world.files), Some(FileChange::Both));
    let names = [before, after].try_map(|document| {
        let bytes = 0..document.world.file(name)?.len();
        let rendered = document.text_index().source(name, bytes).map(|cluster| cluster.text).collect::<String>();
        let data = document.query::<String>("<name>").ok()?;
        Ok::<_, Failure>((rendered, data.into_iter().map(|item| item.value).collect::<Vec<_>>()))
    })?;
    assert_eq!(names, versions.map(|text| (text.to_owned(), vec![text.to_owned()])));
    Ok(())
}

#[test]
fn selection_tracks_a_clipped_chapter_through_a_move_and_reflow() -> Result<(), Failure> {
    let source = r#"#import "/layout/flow.typ": flow
#set page(width: 80pt, height: 72pt, margin: 20pt, bleed: 16pt, fill: none)
#set text(size: 18pt)
#let label = box(width: 8pt, height: 18pt, clip: true)[#box[#include "chapter.typ"]]
#let row = block(height: 16pt)[#place(top + left, dx: 4pt, dy: -8pt, rotate(-24deg, origin: top + left, label))]
#flow((row,), columns: 1)"#;
    let mut editor = project(source)?.into_editor();
    let [chapter, moved] = ["chapter.typ", "part/chapter.typ"].try_map(file_id)?;
    let title = "ÉX";
    editor.revise_files(|files| {
        files.overlay.extend([(chapter, Bytes::from_string(title))]);
        files.layout("layout")
    })?;
    let before = editor.compile::<PagedDocument>()?;
    editor.revise([Change::Move { from: chapter, to: moved }])?;
    let failed = match editor.compile::<PagedDocument>() {
        Err(TypstError::Diagnostics { world: Some(world), .. }) => Ok(world),
        Err(error) => Err(error.into()),
        Ok(_) => Err(Failure::from(Location::caller())),
    }?;
    editor.revise([Change::Write { file: chapter, bytes: Some(Bytes::from_string(r#"#include "part/chapter.typ""#)) }])?;
    assert_eq!(failed.files.changes(&editor.files).collect::<Vec<_>>(), [(chapter, FileChange::Source)]);
    let after = editor.compile::<PagedDocument>()?;
    assert_matches!(failed.source(chapter), Err(FileError::NotFound(_)));

    let page = PagedPosition::ORIGIN.page;
    let tile = IntRect::from_xywh(63, 49, 64, 64).ok_or(Location::caller())?;
    let options = RenderOptions { pixel_per_pt: 2.0.into(), render_bleed: true };
    let documents = [&before, &after];
    let [presented, current] = documents.try_map(|document| {
        document.preview(page, &options, Raster::default(), Some(tile))?.ok_or_else(|| Failure::from(Location::caller()))
    })?;
    assert_matches!(current.changed_rows(Some(&presented)).next(), None);
    let ink = current.pixmap.pixels().iter().position(|pixel| pixel.alpha() == u8::MAX).ok_or(Location::caller())?;
    let width = current.pixmap.width().strict_cast::<usize>();
    let [x, y] = [ink % width, ink / width].map(|pixel| f32::from(pixel.strict_cast::<u16>()) + 0.5);
    let mut click = tiny_skia::Point::from_xy(x, y);
    current.transform.invert().ok_or(Location::caller())?.map_point(&mut click);
    let point = Point::new(Abs::pt(f64::from(click.x)), Abs::pt(f64::from(click.y)));
    let insertion = source.find("row,").ok_or(Location::caller())?;
    editor.edit(editor.main, |source| source.edit(insertion..insertion, "block(height: 32pt), "))?;
    let reflowed = editor.compile::<PagedDocument>()?;
    let [original, revised, paginated] = [&before, &after, &reflowed].map(|document| document.text_index());
    let hit = PagedPosition { page, point };
    let next = PagedPosition { page: const { NonZero::new(2).unwrap() }, point };
    assert_matches!(paginated.at(hit), None);
    let cluster = revised.at(hit).ok_or(Location::caller())?;
    let destinations = [(original.at(hit), chapter), (Some(cluster), moved), (paginated.at(next), moved)];
    destinations.into_iter().try_for_each(|(cluster, file)| {
        let cluster = cluster.ok_or(Location::caller())?;
        let location = cluster.source.as_ref().ok_or(Location::caller())?;
        assert_eq!((location.span.id(), location.bytes.clone(), location.exact), (Some(file), 0..'É'.len_utf8(), true));
        assert!(cluster.bounds.max.x < cluster.quad[2].x);
        Ok::<_, Failure>(())
    })?;
    let ink = ink_bounds(&after.output.pages()[0].frame).ok_or(Location::caller())?;
    assert!(ink.min.y.approx_eq(Abs::pt(20.0)));
    let (transform, _) = cluster.clips().next().ok_or(Location::caller())?;
    let hidden = Point::new(Abs::pt(9.0), Abs::pt(6.0)).transform(transform);
    let radius = Point::splat(Abs::pt(0.25));
    assert_matches!(revised.at(PagedPosition { page, point: hidden }), None);
    assert_matches!(revised.intersect(page, Rect::new(hidden - radius, hidden + radius)).next(), None);
    assert_eq!(paginated.source(moved, 0..title.len()).map(|item| item.text).collect::<String>(), "É");
    assert_matches!(paginated.search("X").next(), None);
    Ok(())
}
