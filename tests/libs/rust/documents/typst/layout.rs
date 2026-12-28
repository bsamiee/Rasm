use core::panic::Location;

use rayon::iter::{ParallelIterator, walk_tree_prefix};
use typst::introspection::DocumentPosition;
use typst::layout::FrameItem;
use typst::visualize::Paint;
use typst::{Feature, Features};
use typst_bundle::Bundle;
use typst_html::{HtmlDocument, HtmlNode, HtmlOptions, attr, tag};
use typst_layout::{Page, PagedDocument};
use typst_svg::SvgOptions;

use crate::errors::Failure;
use crate::fixture::{project, project_at};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn schedule_repeats_active_headers_and_reduces_subtotals_across_page_breaks() -> Result<(), Failure> {
    let source = r##"
#import "/layout/schedule.typ": schedule
#set page(width: 252pt, height: 176pt, margin: 12pt)
#set text(size: 9pt)

#let envelope = range(1, 17).map(quantity => ([Opening #quantity], quantity))
#let roof = (([Outlet], 3), ([Kerb], 7))
#schedule(
  ((title: [Envelope], rows: envelope), (title: [Roof], rows: roof)),
  (
    (title: [Component], width: 1fr, cell: ((name, _)) => name),
    (
      title: [Quantity],
      align: right,
      cell: ((_, quantity)) => {
        if quantity == 7 { table.cell(align: right, fill: rgb("#c93717"), str(quantity)) }
        else { quantity }
      },
      format: str,
      summarize: rows => rows.map(((_, quantity)) => quantity).sum(default: 0),
    ),
  ),
  header: (
    table.header([Component], [Quantity]),
    table.header(level: 2, table.cell(colspan: 2)[Measured openings]),
  ),
  subtotal: [Subtotal],
  total: [Total],
)
"##;
    let mut project = project(source)?;
    project.revise_files(|files| files.layout("layout"))?;
    let document = project.compile::<PagedDocument>()?;
    let pages = document
        .output
        .pages()
        .iter()
        .map(|page| page_text(page).collect::<Vec<_>>())
        .collect::<Vec<_>>();
    assert!(pages.len() >= 3);
    assert!(pages[1].contains(&"Envelope"));
    assert!(pages.iter().all(|page| page.contains(&"Component") && page.contains(&"Quantity") && page.contains(&"Measured openings")));
    let text = pages.into_iter().flatten().collect::<Vec<_>>();
    assert_eq!(text.iter().filter(|&&glyphs| glyphs == "Subtotal").count(), 2);
    assert_eq!(text.iter().filter(|&&glyphs| glyphs == "Total").count(), 1);
    assert!(text.contains(&"136") && text.contains(&"146"));
    assert!(document.output.pages().iter().any(|page| typst_svg::svg(page, &SvgOptions::default()).contains("fill=\"#c93717\"")));
    Ok(())
}

#[test]
fn schedule_closes_a_nested_repeating_header_at_an_unheaded_group() -> Result<(), Failure> {
    let source = r#"
#import "/layout/schedule.typ": schedule
#set page(width: 252pt, height: 176pt, margin: 12pt)
#set text(size: 9pt)
#let rows(title, size) = range(size).map(i => [#title #i])
#schedule(
  (
    (header: table.header(level: 1)[Active scope], rows: rows([First], 16)),
    (header: table.header(level: 4, repeat: false)[Inspection], rows: rows([Interim], 2)),
    (rows: rows([Unnamed], 18)),
  ),
  ((title: [Record], cell: item => item),),
  header: table.header(level: 2)[Records],
)
"#;
    let mut project = project(source)?;
    project.revise_files(|files| files.layout("layout"))?;
    let document = project.compile::<PagedDocument>()?;
    let page = document.output.pages().last().ok_or_else(|| Failure::from(Location::caller()))?;
    let text = page_text(page).collect::<Vec<_>>();
    assert!(text.iter().any(|part| part.starts_with("Unnamed")));
    assert!(!text.contains(&"Active scope"));
    Ok(())
}

fn page_text(page: &Page) -> impl ParallelIterator<Item = &str> {
    walk_tree_prefix(&page.frame, |frame| {
        frame.items().filter_map(|(_, item)| match item {
            FrameItem::Group(group) => Some(&group.frame),
            _ => None,
        })
    })
    .flat_map_iter(|frame| {
        frame.items().filter_map(|(_, item)| match item {
            FrameItem::Text(text) => Some(text.text.as_str()),
            _ => None,
        })
    })
}

#[test]
fn html_schedule_keeps_spanning_headers_and_only_authored_groups() -> Result<(), Failure> {
    let source = r#"
#import "/layout/schedule.typ": schedule
#schedule(
  (
    (rows: (([A], 12, 24),)),
    (header: table.header(level: 2, repeat: false, table.cell(colspan: 3)[East]), rows: (([B], 18, 32),)),
    (
      rows: (([C], 22, 40),),
      row: ((name, _, _), _) => (table.cell(colspan: 3)[Adjustment #name],),
    ),
  ),
  (
    (cell: ((name, _, _)) => name),
    (cell: ((_, width, _)) => str(width)),
    (cell: ((_, _, height)) => str(height)),
  ),
  header: table.header(
    table.cell(rowspan: 2)[Opening],
    table.cell(colspan: 2)[Dimensions],
    [Width], [Height],
  ),
  total: groups => table.footer(
    repeat: false,
    table.cell(colspan: 2)[Records],
    [#groups.map(group => group.rows.len()).sum()],
  ),
)
"#;
    let mut project = project_at("schedule.typ", source, Features::from_iter([Feature::Html]))?;
    project.revise_files(|files| files.layout("layout"))?;
    let document = project.compile::<HtmlDocument>()?;
    let elements = walk_tree_prefix(document.output.root_node(), |node| {
        let children: &[HtmlNode] = match node {
            HtmlNode::Element(element) => &element.children,
            _ => &[],
        };
        children.iter()
    })
    .filter_map(|node| match node {
        HtmlNode::Element(element) => Some(element),
        _ => None,
    })
    .collect::<Vec<_>>();
    let rows = |section| {
        elements.iter().find(|element| element.tag == section).map(|element| {
            element.children.iter().filter(|node| matches!(node, HtmlNode::Element(row) if row.tag == tag::tr)).count()
        })
    };
    assert_eq!([rows(tag::thead), rows(tag::tbody), rows(tag::tfoot)], [Some(2), Some(4), Some(1)]);
    let span = |attribute| {
        elements.iter().filter(|element| element.tag == tag::th).any(|element| element.attrs.get(attribute).is_some_and(|n| n == "2"))
    };
    assert!(span(attr::rowspan) && span(attr::colspan));
    let html = document.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(html.as_slice());
    assert!(html.contains("<th colspan=\"3\">East</th>"));
    assert!(html.contains("<td colspan=\"3\">Adjustment C</td>"));
    assert!(html.contains("<td colspan=\"2\">Records</td><td>3</td>"));
    Ok(())
}

#[test]
fn page_regions_resolve_running_marks_and_folios_independently_of_panel_geometry() -> Result<(), Failure> {
    let source = r##"
#import "/layout/regions.typ": page-regions
#import "/layout/tracks.typ": tracks
#let heading-text(mark) = if mark != none { mark.body.text }
#let phase-text(mark) = if mark != none { mark.value }
#show: page-regions.with(
  width: 280pt, height: 252pt, margin: 20pt, numbering: "i",
  marks: (chapter: heading.where(level: 1), phase: <phase>),
  regions: (
    header: page => [
      #let chapter = page.marks.chapter
      #let phase = page.marks.phase
      #metadata((
        page.physical, page.logical, page.recto,
        (heading-text(chapter.previous), heading-text(chapter.first)),
        (phase-text(phase.previous), phase-text(phase.first), phase-text(phase.last)),
      )) <running>
    ],
    footer: page => [#metadata((page.physical, page.logical, page.numbering)) <folio>],
  ),
)

= Envelope
#metadata("inspection") <phase>
#let panel(mark) = [#metadata(mark) #label(mark) #mark]
#tracks((panel("wide-a"), panel("wide-b")), minimum: 40% + 15pt, gutter: 12pt)
#block(width: 100pt)[
  #tracks((panel("narrow-a"), panel("narrow-b")), minimum: 40% + 15pt, gutter: 12pt)
]
#metadata("assembly") <phase>
#pagebreak()
#counter(page).update(20)
Continued.
#pagebreak()
= Roof
#metadata("closure") <phase>
New section.
"##;
    let mut project = project(source)?;
    project.revise_files(|files| files.layout("layout"))?;
    let document = project.compile::<PagedDocument>()?;
    let pages = document.output.pages();
    itertools::assert_equal(pages.iter().map(|page| page.number), [1, 20, 21]);
    let running = document
        .query::<(usize, usize, bool, (Option<String>, Option<String>), (Option<String>, Option<String>, Option<String>))>("<running>")
        .ok()?;
    itertools::assert_equal(
        running.iter().map(|item| {
            let (physical, logical, recto, (previous, first), (last_phase, start_phase, end_phase)) = &item.value;
            (
                *physical,
                *logical,
                *recto,
                (previous.as_deref(), first.as_deref()),
                (last_phase.as_deref(), start_phase.as_deref(), end_phase.as_deref()),
            )
        }),
        [
            (1, 1, true, (None, Some("Envelope")), (None, Some("inspection"), Some("assembly"))),
            (2, 2, false, (Some("Envelope"), None), (Some("assembly"), None, None)),
            (3, 21, true, (Some("Envelope"), Some("Roof")), (Some("assembly"), Some("closure"), Some("closure"))),
        ],
    );
    let folios = document.query::<(usize, usize, String)>("<folio>").ok()?;
    itertools::assert_equal(
        folios.iter().map(|item| (item.value.0, item.value.1, item.value.2.as_str())),
        [(1, 1, "i"), (2, 20, "i"), (3, 21, "i")],
    );

    let position = |name| {
        document.select(&format!("<{name}>"))?.next().and_then(|element| element.position).and_then(DocumentPosition::as_paged).ok_or_else(|| Failure::from(Location::caller()))
    };
    let [wide_left, wide_right, narrow_top, narrow_bottom] = ["wide-a", "wide-b", "narrow-a", "narrow-b"].try_map(position)?;
    assert_eq!(wide_left.point.y, wide_right.point.y);
    assert!(wide_left.point.x < wide_right.point.x);
    assert_eq!(narrow_top.point.x, narrow_bottom.point.x);
    assert!(narrow_top.point.y < narrow_bottom.point.y);
    Ok(())
}

#[test]
fn page_regions_scope_running_marks_to_their_own_matter_and_preserve_html_headings() -> Result<(), Failure> {
    let source = r#"
#import "/layout/regions.typ": page-regions
#let volume = page-regions.with(
  width: 240pt, height: 160pt, margin: 20pt,
  marks: (chapter: heading.where(level: 1),),
  regions: (header: page => [
    #let chapter = page.marks.chapter
    #let active = if chapter.first != none { chapter.first } else { chapter.previous }
    #metadata((if active != none { active.body.text }, chapter.first != none, page.physical)) <running>
  ],),
)
#document("first.pdf", volume[
  = First chapter
  Body text.
])
#document("second.pdf", volume[
  Opening material.
  #pagebreak()
  = Second chapter
  Body text.
] + volume[
  Appendix opening.
])
#document("reader.html", volume[
  = Reader edition <reader>
  HTML keeps its semantic heading.
])
"#;
    let mut project = project_at("regions.typ", source, Features::from_iter([Feature::Bundle, Feature::Html]))?;
    project.revise_files(|files| files.layout("layout"))?;
    let document = project.compile::<Bundle>()?;
    let running = document.query::<(Option<String>, bool, usize)>("<running>").ok()?;
    itertools::assert_equal(
        running.iter().map(|item| {
            let (chapter, opens, physical) = &item.value;
            (item.path.as_ref().map(|path| path.get_without_slash()), chapter.as_deref(), *opens, *physical)
        }),
        [
            (Some("first.pdf"), Some("First chapter"), true, 1),
            (Some("second.pdf"), None, false, 1),
            (Some("second.pdf"), Some("Second chapter"), true, 2),
            (Some("second.pdf"), None, false, 3),
        ],
    );
    let reader = document.select("<reader>")?.next().ok_or_else(|| Failure::from(Location::caller()))?;
    assert!(matches!(reader.position, Some(DocumentPosition::Html(_))));
    assert_eq!(reader.path.as_ref().map(|path| path.get_without_slash()), Some("reader.html"));
    Ok(())
}

#[test]
fn html_tracks_preserve_native_spans_and_reflow_inside_authored_figures() -> Result<(), Failure> {
    let source = r#"
#import "/layout/tracks.typ": tracks
#figure(
  tracks((grid.cell(colspan: 2)[First], [Second], [Third]), minimum: 40% + 15pt, gutter: 12pt, columns: 2),
  kind: image,
  caption: [Responsive plate],
)
#tracks((grid.cell(rowspan: 2, x: 0, y: 0)[Label], [A], [B], [C], [D]), columns: (30pt, 1fr, 2fr), rows: (auto, 28pt))
#set text(dir: rtl)
#tracks(([A], [B]), columns: (1.234567fr, 50% - 8pt))
"#;
    let mut project = project_at("tracks.typ", source, Features::from_iter([Feature::Html]))?;
    project.revise_files(|files| files.layout("layout"))?;
    let document = project.compile::<HtmlDocument>()?;
    let html = document.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(html.as_slice());
    assert!(html.contains("<figcaption") && html.contains("Responsive plate"));
    assert!(html.contains("repeat(var(--columns),minmax(0,1fr))") && html.contains("grid-column:auto / span min(2,var(--columns))"));
    assert!(html.contains("grid-template-columns:30pt minmax(0,1fr) minmax(0,2fr)") && html.contains("grid-row:1 / span 2"));
    assert!(html.contains("gap:12pt"));
    assert!(html.contains("minmax(0,1.234567fr) calc(50% - 8pt)") && html.contains("dir=\"rtl\""));
    Ok(())
}

#[test]
fn intervals_scale_clipped_marks_and_preserve_visible_readouts() -> Result<(), Failure> {
    let source = r##"
#import "/layout/intervals.typ": intervals
#set page(width: 250pt, height: 340pt, margin: 12pt)
#set text(size: 10pt)
#let chart = intervals.with(
  (
    (label: [Probe *north*], estimate: -1, bounds: (-6, 0), detail: [−1.00 µm]),
    (label: [Probe south], estimate: none),
  ),
  domain: (-4, 4),
  reference: 0,
  tolerance: (-2, 2),
  format: value => [#value µm],
  missing: [No observation],
  ink: rgb("#206080"),
)
#block(width: 96pt, chart())
#block(width: 200pt, chart())
"##;
    let mut project = project_at("intervals.typ", source, Features::from_iter([Feature::Html]))?;
    project.revise_files(|files| files.layout("layout"))?;
    let paged = project.compile::<PagedDocument>()?;
    let widths = paged
        .output
        .pages()
        .iter()
        .flat_map(|page| {
            walk_tree_prefix(&page.frame, |frame| {
                frame.items().filter_map(|(_, item)| match item {
                    FrameItem::Group(group) => Some(&group.frame),
                    _ => None,
                })
            })
            .flat_map_iter(|frame| {
                frame.items().filter_map(|(_, item)| match item {
                    FrameItem::Shape(shape, _) if matches!(&shape.fill, Some(Paint::Solid(color)) if color.to_hex() == "#206080") => Some(shape.bbox(false).size().x.to_pt()),
                    _ => None,
                })
            })
            .collect::<Vec<_>>()
        })
        .collect::<Vec<_>>();
    assert_eq!(widths.len(), 4);
    let bounds = widths.into_iter().filter(|&width| width > 5.0).collect::<Vec<_>>();
    assert_eq!(bounds.len(), 2);
    assert!(bounds.iter().any(|width| (width - 46.7).abs() < 0.01));
    assert!(bounds.iter().any(|width| (width - 98.7).abs() < 0.01));

    let web = project.compile::<HtmlDocument>()?.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(web.as_slice());
    assert!(html.contains("<strong>north</strong>") && html.contains("−1.00 µm") && html.contains("No observation"));
    assert!(html.contains("aria-hidden=\"true\"") && html.contains("width:calc(50% + 0.12em)"));
    assert!(html.contains("Reference 0 µm") && html.contains("Tolerance −2 µm–2 µm"));
    assert_eq!(html.matches("background:#206080").count(), 4);
    Ok(())
}

#[test]
fn measured_flow_keeps_records_together_and_fits_variants_without_scaling_semantic_html() -> Result<(), Failure> {
    let source = r#"
#import "/document/flow.typ": flow
#import "/document/fit.typ": fit-text, fit-variant
#set page(width: 260pt, height: 200pt, margin: 10pt)
#let row(id) = block(height: 18pt)[#metadata(id) <row> #id]
#flow(range(4), render: row, columns: 2, gap: 2pt, gutter: 10pt,
  penalty: (a, b) => if a == 1 { none } else { 0 })
#fit-variant((box(width: 80pt)[Wide version], [Short]), width: 50pt, html: [Full title])
#fit-text(size => [#metadata(size.pt()) <chosen> #box(width: 2 * size)[X]],
  width: 10%, height: 30pt, min: 8pt, max: 16pt, samples: 5, html: [Semantic heading])
"#;
    let mut project = project(source)?;
    project.revise_files(|files| files.layout("document"))?;
    let pages = project.compile::<PagedDocument>()?;
    let rows = pages.query::<usize>("<row>").ok()?;
    let columns = rows.iter().filter_map(|item| match item.position {
        Some(DocumentPosition::Paged(position)) => Some((item.value, position.point.x)),
        _ => None,
    }).collect::<Vec<_>>();
    assert!(matches!(&columns[..], [(0, first), (1, left), (2, right), (3, last)] if first < last && left == right));
    assert!(matches!(&pages.query::<f64>("<chosen>").ok()?[..], [chosen] if (chosen.value - 12.0).abs() < f64::EPSILON));
    assert!(pages.output.pages().iter().any(|page| page_text(page).any(|run| run == "Short")));
    let web = project.compile::<HtmlDocument>()?.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(&web);
    assert!(html.contains("Full title") && html.contains("Semantic heading") && !html.contains("Short"));
    Ok(())
}

#[test]
fn flow_keeps_constrained_pairs_on_one_page_in_reading_order() -> Result<(), Failure> {
    let mut project = project(r#"
#import "/layout/flow.typ": flow
#set page(width: 190pt, height: 116pt, margin: 10pt)
#flow(range(16), height: 62.5%, render: id => block(height: 30pt)[#metadata(id) <row> #id],
  gap: 2pt, columns: 2, penalty: (a, b) => if a in (2, 7, 12) { none } else { 0 })
"#)?;
    project.revise_files(|files| files.layout("layout"))?;
    let document = project.compile::<PagedDocument>()?;
    let positions = document.query::<usize>("<row>").ok()?.into_iter().filter_map(|item| match item.position {
        Some(DocumentPosition::Paged(position)) => Some((item.value, position.page, position.point.x)),
        _ => None,
    }).collect::<Vec<_>>();
    itertools::assert_equal(positions.iter().map(|row| row.0), 0..16);
    assert!(positions.array_windows().all(|[(id, page, x), (_, next, y)]| page <= next && (![2, 7, 12].contains(id) || (page, x) == (next, y))));
    Ok(())
}

#[test]
fn intervals_scale_dates_on_both_targets() -> Result<(), Failure> {
    let source = r##"
#import "/layout/intervals.typ": intervals
#set page(width: 224pt, height: 168pt, margin: 12pt)
#set text(size: 10pt, dir: rtl)
#let date(day) = datetime(year: 2026, month: 4, day: day)
#intervals(
  ((label: [Survey], estimate: date(6), bounds: (date(1), date(11))),),
  format: value => value.display(),
  ink: rgb("#206080"),
)
"##;
    let mut project = project_at("survey.typ", source, Features::from_iter([Feature::Html]))?;
    project.revise_files(|files| files.layout("layout"))?;
    let print = project.compile::<PagedDocument>()?;
    assert!(print.output.pages().iter().any(|page| typst_svg::svg(page, &SvgOptions::default()).contains("fill=\"#206080\"")));

    let web = project.compile::<HtmlDocument>()?.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(web.as_slice());
    assert!(html.contains("2026-04-06") && html.contains("2026-04-01") && html.contains("2026-04-11"));
    assert!(html.contains("left:calc(50% - 0.22em)"));
    assert!(html.contains("dir=\"ltr\"") && html.matches("dir=\"auto\"").count() == 2);
    Ok(())
}

#[test]
fn intrinsic_layout_reserves_panel_and_interval_widths() -> Result<(), Failure> {
    let source = r#"
#import "/layout/tracks.typ": tracks
#import "/layout/intervals.typ": intervals
#set page(width: auto, height: auto, margin: 0pt)
#set text(size: 10pt)
#let panel(id) = [#metadata(id) #label(id) #id]
#tracks((panel("first"), panel("second")), minimum: 40% + 15pt, gutter: 12pt)
#pagebreak()
#set text(dir: rtl)
#let tick(value) = if value == 0 {
  box(width: 90pt)[#set text(dir: ltr); #metadata("minimum") <minimum> Start]
} else if value == 10 {
  box(width: 90pt)[#set text(dir: ltr); #metadata("maximum") <maximum> End]
} else {
  str(value)
}
#intervals(
  ((label: [Survey], estimate: 3, detail: [Observed]),),
  domain: (0, 10),
  reference: 5,
  reference-label: box(width: 210pt)[Reference],
  format: tick,
)
"#;
    let mut project = project(source)?;
    project.revise_files(|files| files.layout("layout"))?;
    let print = project.compile::<PagedDocument>()?;
    let position = |label| {
        print.select(label)?.next().and_then(|element| element.position).and_then(DocumentPosition::as_paged).ok_or_else(|| Failure::from(Location::caller()))
    };
    let [first, second, lower, upper] = ["<first>", "<second>", "<minimum>", "<maximum>"].try_map(position)?;
    assert_eq!(first.point.y, second.point.y);
    assert!(((second.point.x - first.point.x).to_pt() - 111.0).abs() < 0.01);
    assert!(lower.point.x < upper.point.x);
    assert!((upper.point.x - lower.point.x).to_pt() >= 120.0);
    Ok(())
}

#[test]
fn diverging_bars_group_by_the_original_value_and_publish_ordered_intervals() -> Result<(), Failure> {
    let source = r#"
#import "/figures/plot.typ": accumulate, series, plot
#let readings = (("A", 3), ("B", 4), ("A", -1), ("B", 2), ("A", -3))
#let amounts = accumulate(readings, (prior, row) => (prior, prior + row.last()),
  by: row => range(40) + (row.first(), row.last() < 0))
#metadata(amounts.map(row => row.interval)) <bounds>
#let layer = series(amounts, x: row => row.record.first(), y: _ => none, interval: row => row.interval,
  mark: marks => (marks.bars)(fill: teal))
#plot(layer, x: (label: [Zone],), alt: "Changes by zone")
"#;
    let mut project = project_at("chart.typ", source, Features::from_iter([Feature::Html]))?;
    project.revise_files(|files| files.figures("figures"))?;
    let print = project.compile::<PagedDocument>()?;
    let intervals = print.query::<[(i32, i32); 5]>("<bounds>").ok()?;
    assert_eq!(intervals[0].value, [(0, 3), (0, 4), (0, -1), (4, 6), (-1, -4)]);
    let web = project.compile::<HtmlDocument>()?.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(&web);
    assert!(html.contains("<svg") && html.contains("<td>B</td><td>4</td><td>6</td>"));
    assert!(html.contains("<td>A</td><td>−1</td><td>−4</td>"));
    Ok(())
}

#[test]
fn automatic_ranks_and_routing_share_physical_and_relative_port_offsets() -> Result<(), Failure> {
    let mut project = project(r#"
#import "/figures/network.typ": network
#import "/figures/routes.typ": route
#let connect(frames, from, to, ..options) = {
  let points = route(frames, from, to, ..options)
  assert.eq(points.first(), (frames.a.x + frames.a.width, frames.a.y + 9pt))
  assert.eq(points.last(), (frames.b.x, frames.b.y + 9pt))
  points
}
#network((a: [In], b: [Out]),
  ((from: "a", to: "b", from-port: (right, 9pt), to-port: ((left, 25% + 2pt), top, bottom)),),
  node: (_, body) => box(width: 40pt, height: 28pt, body), routing: connect)
"#)?;
    project.revise_files(|files| files.figures("figures"))?;
    project.compile::<PagedDocument>()?;
    Ok(())
}

#[test]
fn nested_networks_keep_titles_native_and_emit_editable_curves() -> Result<(), Failure> {
    let mut project = project(r#"
#import "/graphics/network.typ": network
#set page(width: auto, height: auto, margin: 0pt)
#let place(sizes, edges, groups: (:)) = {
  let graph = sys.shoal(sizes, edges, groups: groups, routing: "basis")
  let room = graph.groups.recovery
  let hall = graph.groups.hall
  assert(room.x >= hall.x and room.y >= hall.y)
  assert(room.x + room.width <= hall.x + hall.width)
  assert.ne(room.title-position, none)
  assert(graph.edges.any(edge => edge.path.commands.any(part => part.func() == curve.cubic)))
  let rounded = sys.shoal(sizes, edges, groups: groups, routing: 5pt)
  assert(rounded.edges.all(edge => edge.path.commands.first().func() == curve.move))
  graph
}
#network(
  (inlet: [Inlet], hot: [Heat], cold: [Cool], outlet: [Outlet]),
  ((from: "inlet", to: "cold"), (from: "inlet", to: "hot"),
   (from: "cold", to: "outlet"), (from: "hot", to: "outlet", label: [Supply])),
  node: (id, body) => (
    body: ellipse(width: 54pt, height: 26pt, body),
    parent: if id in ("hot", "cold") { "recovery" } else { "hall" },
    contour: ellipse,
  ),
  groups: (
    recovery: (title: [Exchanger], parent: "hall", padding: 12pt),
    hall: (title: [Plant], padding: 1em),
  ),
  layout: place,
)
#network(
  (pump: [Pump], turbine: [Turbine]),
  ((from: "pump", to: "turbine", from-port: (right, 25%), to-port: left,
    via: ((70pt, 7pt), (70pt, 60pt)), bounds: (x: -30pt, y: 0pt, width: 240pt, height: 96pt),
    start-label: [P1], label: [Feed], label-position: (90pt, 32pt), end-label: [T2]),),
  positions: (pump: (-18pt, 0pt), turbine: (122pt, 46pt)),
  node: (_, body) => (body: ellipse(width: 64pt, height: 28pt, body), parent: "line", contour: ellipse),
  groups: (
    line: (title: [Machine line], parent: "plant", padding: 12pt),
    plant: (title: [Power station], padding: 1em),
  ),
)
"#)?;
    project.revise_files(|files| files.figures("graphics"))?;
    let document = project.compile::<PagedDocument>()?;
    let page = document.output.pages().first().ok_or_else(|| Failure::from(Location::caller()))?;
    let text = page_text(page).collect::<Vec<_>>();
    assert!(["Plant", "Exchanger", "Supply", "Heat", "Cool"].iter().all(|label| text.contains(label)));
    Ok(())
}

#[test]
fn native_layout_places_measured_nodes_and_routes_each_edge_occurrence() -> Result<(), Failure> {
    let mut project = project(r#"
#import "/graphics/network.typ": network
#set page(width: auto, height: auto, margin: 0pt)
#let geometry(sizes, edges) = {
  let plan = sys.shoal(sizes, edges, direction: rtl, width: 340pt)
  let start = plan.nodes.at("edges")
  let end = plan.nodes.outlet
  assert(start.x >= end.x + end.width)
  assert.eq((start.width, start.height), (80pt, 30pt))
  assert.eq(plan.edges.len(), edges.len())
  assert.ne(plan.edges.at(0).points, plan.edges.at(1).points)
  assert(plan.edges.all(edge => edge.points.len() >= 2))
  assert.eq(plan.edges.first().points.first(), (start.x, start.y + 9pt))
  assert.eq(plan.edges.first().points.last().first(), end.x + end.width)
  assert(plan.edges.last().reversed or plan.edges.first().reversed)
  assert.ne(plan.edges.first().label-position, none)
  plan
}
#network(
  (edges: [Feeder $U_1$], outlet: [Meter]),
  ((from: "edges", to: "outlet", from-port: (left, 30%), to-port: right, label: [Supply]),
   (from: "edges", to: "outlet", label: [Reserve]),
   (from: "outlet", to: "edges", label: [Return])),
  node: (_, body) => block(width: 80pt, height: 30pt, body),
  layout: geometry,
  routing: (..args) => panic("the layout already supplied connectors"),
)
"#)?;
    project.revise_files(|files| files.figures("graphics"))?;
    let document = project.compile::<PagedDocument>()?;
    let labels = page_text(document.output.pages().first().ok_or_else(|| Failure::from(Location::caller()))?).collect::<Vec<_>>();
    assert!(["Meter", "Supply", "Reserve", "Return"].iter().all(|label| labels.contains(label)), "{labels:?}");
    Ok(())
}

#[test]
fn network_exposes_the_same_route_as_print_graphics_and_accessible_web_content() -> Result<(), Failure> {
    let mut project = project(r#"
#import "/graphics/network.typ": network
#import "/graphics/routes.typ": route
#let detour(boxes, from, to, ..settings) = {
  let path = route(boxes, from, to, ..settings)
  let obstacle = boxes.guard
  assert(path.any(p => p.last() < obstacle.y or p.last() > obstacle.y + obstacle.height))
  path
}
#network(
  (source: [Inlet], guard: [Filter], sink: [Outlet]),
  ((from: "source", to: "sink", from-port: right, to-port: left, label: [Bypass]),),
  positions: (source: (0pt, 0pt), guard: (84pt, 0pt), sink: (168pt, 0pt)),
  node: (_, body) => block(width: 48pt, height: 28pt, body),
  routing: detour,
  alt: "Water bypasses the filter.",
)
"#)?;
    project.revise_files(|files| files.figures("graphics"))?;
    let print = project.compile::<PagedDocument>()?;
    assert!(print.output.pages().iter().any(|page| page_text(page).any(|text| text == "Bypass")));
    let web = project.compile::<HtmlDocument>()?.html(&HtmlOptions::default())?;
    let html = String::from_utf8_lossy(&web);
    assert!(html.contains("Water bypasses the filter.") && html.contains("source → sink Bypass"));
    assert!(html.contains("<svg") && html.contains("aria-hidden=\"true\""));
    Ok(())
}
