use core::assert_matches;
use core::convert::identity;
use std::sync::Arc;

use merman::svg::export::NativeFontLimits;
use merman::{OperationControl, RenderError, Renderer, SvgRequest};
use rasm_typst::diagrams::{self, BlockId};
use rasm_typst::{Change, TypstError};
use rayon::iter::{Either, IntoParallelRefIterator as _, ParallelIterator, walk_tree_prefix};
use rstest::rstest;
use typst::foundations::Bytes;
use typst::layout::{Abs, FrameItem};
use typst::syntax::Source;
use typst::visualize::ImageKind;
use typst_layout::PagedDocument;

use crate::errors::Failure;
use crate::fixture::{file_id, project};

// --- [FIXTURES] ------------------------------------------------------------------------

fn items(output: &PagedDocument) -> impl ParallelIterator<Item = &FrameItem> {
    output
        .pages()
        .par_iter()
        .flat_map_iter(|page| page.frame.items())
        .flat_map(|root| {
            walk_tree_prefix(root, |(_, item)| match item {
                FrameItem::Group(group) => group.frame.items(),
                _ => [].iter(),
            })
        })
        .map(|(_, item)| item)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::non_mermaid("```rust\nfn ignored() {}\n```", &[])]
#[case::multiple("```mermaid\ngraph LR\nA --> B\n```\n\n```mermaid\ngraph TD\nC --> D\n```", &["graph LR\nA --> B", "graph TD\nC --> D"])]
fn blocks_extracts_dedented_mermaid_in_source_order(#[case] text: &str, #[case] expected: &[&str]) {
    let extracted = diagrams::blocks(&Source::detached(text));
    itertools::assert_equal(extracted.map(|(_, block)| block), expected.iter().copied().map(typst::foundations::Str::from));
}

#[test]
fn editing_one_diagram_reuses_its_identity_without_aliasing_its_neighbour() -> Result<(), Failure> {
    let mut compiler = diagrams::Compiler::default();
    let control = OperationControl::new();
    let project = project("#show: sys.mermaid\n```mermaid\ngraph TD\nA --> One\n```\n\n```mermaid\ngraph TD\nA --> Two\n```")?;
    let mut editor = project.editor();
    let original = compiler.compile::<PagedDocument>(&editor, &control);
    original.output?;
    editor.edit(editor.main, |source| {
        let changed = source.text().replace("One", "Next");
        source.replace(&changed)
    })?;
    let revised = compiler.compile::<PagedDocument>(&editor, &control);
    revised.output?;
    assert_matches!((&original.evidence, &revised.evidence), (deref!([(source_id, first), (other_id, second)]), deref!([(edited_id, changed), (retained_id, kept)]))
        if source_id == edited_id && other_id == retained_id && source_id != other_id && !Arc::ptr_eq(first, changed) && Arc::ptr_eq(second, kept));
    editor.revise([Change::Write { file: editor.main, bytes: Some(Bytes::from_string("All diagrams removed")) }])?;
    compiler.compile::<PagedDocument>(&editor, &control).output?;
    let restored = compiler.compile::<PagedDocument>(&project, &control);
    restored.output?;
    assert_matches!((&original.evidence, &restored.evidence), (deref!([_, (_, prior)]), deref!([_, (_, current)])) if !Arc::ptr_eq(prior, current));
    control.cancel();
    let cancelled = compiler.compile::<PagedDocument>(&project, &control);
    assert_matches!(cancelled.errors.as_slice(), [TypstError::Diagram { source, .. }, _] if matches!(source.as_ref(), RenderError::Cancelled(_)));
    Ok(())
}

#[test]
fn compile_renders_indented_imported_and_read_mermaid_blocks_but_keeps_invalid_raw() -> Result<(), Failure> {
    let main_src = "\
#import \"main.mermaid.typ\": child_chart
#import \"detail.mmd\": detail_chart
#show: sys.mermaid
#let literal = read(\"literal.typ\")

#let wrapper() = [
  ```mermaid
  sequenceDiagram
    IndentedA->>IndentedB: Ping
  ```
]

#wrapper()
#child_chart()
#detail_chart()
#raw(read(\"chart.mmd\"), lang: \"mermaid\", block: true)

```mermaid
totally_invalid_mermaid_keyword ???
```
";
    let child_src = "\
#let child_chart() = [
  ```mermaid
  sequenceDiagram
    ChildTop->>ChildBottom: Done
  ```
]
#let unused_chart() = [
  ```mermaid
  not_a_diagram_in_an_unused_import
  ```
]
";
    let chart = "sequenceDiagram\nMmdOne->>MmdTwo: Read";
    let detail_src = "#let detail_chart() = [```mermaid\nflowchart TD\nDiscovery --> Inclusion\n```]";
    let literal_src = "```mermaid\nnot_a_diagram_and_never_included\n```";

    let mut project = project(main_src)?;
    let child = file_id("main.mermaid.typ")?;
    let detail = file_id("detail.mmd")?;
    let mmd = file_id("chart.mmd")?;
    let dependencies = [(child, Bytes::from_string(child_src)), (detail, Bytes::from_string(detail_src)), (mmd, Bytes::from_string(chart)), (file_id("literal.typ")?, Bytes::from_string(literal_src))];
    project.revise_files(|files| files.overlay.extend(dependencies));
    let renderer = Renderer::new();
    let control = OperationControl::new();
    let request = diagrams::svg_request(&project.fonts, ["DejaVu Sans Mono", "Libertinus Serif"], SvgRequest::default(), NativeFontLimits::default(), &control)?;

    let compilation = diagrams::Compiler::new(renderer, request).compile::<PagedDocument>(&project, &control);
    let document = compilation.output?;
    itertools::assert_equal(compilation.evidence.iter().map(|(id, _)| id.file), [mmd, detail, child, project.main]);

    let (alts, text): (Vec<_>, String) = items(&document.output)
        .filter_map(|item| match item {
            FrameItem::Image(image, ..) => image.alt().map(Either::Left),
            FrameItem::Text(text) => Some(Either::Right(text.text.as_str())),
            _ => None,
        })
        .partition_map(identity);
    assert_eq!(alts, ["sequenceDiagram\n  IndentedA->>IndentedB: Ping", "sequenceDiagram\n  ChildTop->>ChildBottom: Done", "flowchart TD\nDiscovery --> Inclusion", chart]);
    assert!(text.contains("totally_invalid_mermaid_keyword ???"), "invalid Mermaid must remain raw, got {text}");
    assert_matches!(compilation.errors.as_slice(), [TypstError::Diagram { block: BlockId { file, index: 1 }, source }]
        if *file == project.main && matches!(source.as_ref(), RenderError::Parse(_) | RenderError::NoDiagram));
    Ok(())
}

#[test]
fn rendered_geometry_can_reveal_a_dependency_and_retire_the_discovery_error() -> Result<(), Failure> {
    let source = r#"
#show: sys.mermaid.with(height: 80pt)
#let pivot = raw(read("pivot.mmd"), lang: "mermaid", block: true)
#pivot
#context {
  let path = if measure(pivot).height > 50pt { "details.mmd" } else { "draft.mmd" }
  raw(read(path), lang: "mermaid", block: true)
}
"#;
    let mut project = project(source)?;
    let [pivot, details, draft] = ["pivot.mmd", "details.mmd", "draft.mmd"].try_map(file_id)?;
    project.revise_files(|files| {
        files.overlay.extend([
            (pivot, Bytes::from_string("flowchart TD\nPlan --> Confirm")),
            (details, Bytes::from_string("flowchart TD\nConfirm --> Build")),
            (draft, Bytes::from_string("discarded_invalid_draft")),
        ])
    });

    let mut compiler = diagrams::Compiler::default();
    let compilation = compiler.compile::<PagedDocument>(&project, &OperationControl::new());
    let document = compilation.output?;
    itertools::assert_equal(compilation.evidence.iter().map(|(id, _)| id.file), [details, pivot]);
    assert!(compilation.errors.is_empty());
    let images = items(&document.output).filter(|item| matches!(item, FrameItem::Image(..))).count();
    assert_eq!(images, 2);
    Ok(())
}

#[test]
fn computed_mermaid_blocks_render_each_distinct_value_from_the_same_expression() -> Result<(), Failure> {
    let project = project(
        r#"
#show: sys.mermaid
#let chart(n) = raw("flowchart LR\nStart --> " + n, lang: "mermaid", block: true)
#chart("Confirm")
#chart("Build")
"#,
    )?;
    let mut compiler = diagrams::Compiler::default();
    let compilation = compiler.compile::<PagedDocument>(&project, &OperationControl::new());
    let document = compilation.output?;
    let mut alts = items(&document.output)
        .filter_map(|item| match item {
            FrameItem::Image(image, ..) => image.alt(),
            _ => None,
        })
        .collect::<Vec<_>>();
    alts.sort_unstable();
    assert_eq!(alts, ["flowchart LR\nStart --> Build", "flowchart LR\nStart --> Confirm"]);
    assert_matches!(compilation.evidence.as_slice(), [(BlockId { file, index: 0 }, first), (BlockId { file: repeated, index: 1 }, second)]
        if *file == project.main && file == repeated && !Arc::ptr_eq(first, second));
    assert!(compilation.errors.is_empty());
    Ok(())
}

#[test]
fn authored_diagrams_compile_from_data_with_native_placement_and_fallback() -> Result<(), Failure> {
    let source = r#"
#import "/charts/mermaid.typ": mermaid
#import "/charts/flowchart.typ": flowchart
#import "/charts/sequence.typ": sequence
#import "/charts/entities.typ": entities
#import "/charts/gantt.typ": gantt
#import "/charts/states.typ": states
#import "/charts/sankey.typ": sankey
#import "/charts/classes.typ": classes
#import "/charts/architecture.typ": architecture
#let labels = (cold: "Inlet \"A\"", hot: "Heater", out: "ΔT | outlet")
#let graph = flowchart(labels, (labels.keys(),), direction: "LR", config: (theme: "neutral"), description: "Circuit: inlet & outlet")
#let timing = gantt((
  start: (start: datetime(year: 2026, month: 6, day: 8), end: duration(days: 2)),
  sample: (start: "start", milestone: true),
))
#let exchange = sequence((probe: "Probe A", hub: "Log"), (
  (from: "probe", to: "hub", message: "ΔT: 3.2; stored"),
))
#let schema = entities((
  sensor: (fields: (id: (type: "uuid")), primary: ("id",)),
  sample: (fields: (owner: (type: "uuid")), references: ((table: "sensor", fields: ("owner",), label: "reports"),)),
), ((from: "sample", to: "sample", from-cardinality: (0, 1), to-cardinality: (0, none), label: "precedes"),))
#let cycle = states((hot: "Heat", cool: "Cool"), (
  (from: none, to: "hot"), (from: "hot", to: "cool", guard: "Stable"), (from: "cool", to: none),
))
#let streams = sankey((
  (path: ("Supply", "Valve", "Pipe"), weight: decimal("0.2")),
  (path: ("Supply", "Valve", "Bypass"), weight: decimal("0.7")),
), description: "Combined supply", config: (sankey: (showValues: true)))
#let model = classes((Station: (fields: (sensor: (type: "Probe", ownership: "composition"))), Probe: (:)))
#let devices = architecture((node: "Probe", hub: "Logger"), (("node", "hub"),))
#metadata(streams) <streams>
#for (name, drawing) in (Circuit: graph, Timing: timing, Exchange: exchange, Schema: schema, Cycle: cycle, Streams: streams, Model: model, Devices: devices) {
  let alt = if name in ("Circuit", "Streams") { auto } else { name }
  figure(mermaid(drawing, alt: alt, width: 110pt), kind: image, caption: name)
}
#mermaid("not_a_diagram", fallback: [#metadata("unavailable") <fallback>])
"#;
    let mut project = project(source)?;
    project.revise_files(|files| files.diagrams("charts"))?;
    let mut compiler = diagrams::Compiler::default();
    let compilation = compiler.compile::<PagedDocument>(&project, &OperationControl::new());
    let document = compilation.output?;
    assert_matches!(compilation.errors.as_slice(), [TypstError::Diagram { .. }]);
    assert_eq!(compilation.evidence.len(), 8);
    assert!(items(&document.output).any(|item| matches!(item,
        FrameItem::Image(image, ..) if image.alt() == Some("Combined supply")
            && matches!(image.kind(), ImageKind::Svg(svg) if svg.data().as_str().is_ok_and(|xml| xml.contains("<tspan") && !xml.contains("Valve\n0.9")))
    )));
    assert_matches!(&document.query::<String>("<streams>").ok()?, deref!([streams]) if streams.value.contains("0.9"));
    assert_matches!(&document.query::<String>("<fallback>").ok()?, deref!([fallback]) if fallback.value == "unavailable");
    let images = items(&document.output)
        .filter_map(|item| match item {
            FrameItem::Image(image, size, _) => Some((image.alt(), size.x)),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert!(images.iter().all(|(_, width)| width.approx_eq(Abs::pt(110.0))));
    itertools::assert_equal(images.into_iter().map(|(label, _)| label), ["Circuit: inlet & outlet", "Timing", "Exchange", "Schema", "Cycle", "Combined supply", "Model", "Devices"].map(Some));
    let mut draft = document.world.editor();
    draft.revise([Change::Write { file: draft.main, bytes: Some(Bytes::from_string("#include \"missing.typ\"")) }])?;
    let missing = file_id("missing.typ")?;
    assert_matches!(compiler.compile::<PagedDocument>(&draft, &OperationControl::new()).output,
        Err(TypstError::Diagnostics { world: Some(world), .. }) if world.files.ids().any(|id| id == missing));
    Ok(())
}

#[test]
fn duplicated_mermaid_shares_the_svg_and_keeps_image_options_at_each_placement() -> Result<(), Failure> {
    let block = "```mermaid\nflowchart LR\nStart --> Finish\n```";
    let project = project(format!("#show: sys.mermaid.with(alt: \"Building access\", width: 42pt)\n{block}\n\n{block}"))?;
    let compilation = diagrams::Compiler::default().compile::<PagedDocument>(&project, &OperationControl::new());
    let document = compilation.output?;
    assert_matches!(compilation.evidence.as_slice(), [(BlockId { file, index: 0 }, svg), (BlockId { file: repeated, index: 1 }, duplicate)]
        if *file == project.main && file == repeated && Arc::ptr_eq(svg, duplicate));
    let images = items(&document.output)
        .filter_map(|item| match item {
            FrameItem::Image(image, size, _) => Some((image.alt(), size.x)),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(images, [(Some("Building access"), Abs::pt(42.0)); 2]);
    assert_matches!(compilation.errors.as_slice(), []);
    Ok(())
}
