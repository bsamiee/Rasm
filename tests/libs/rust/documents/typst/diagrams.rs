use core::assert_matches;

use merman::svg::export::NativeFontLimits;
use merman::{OperationControl, RenderError, Renderer, SvgRequest};
use rasm_typst::{TypesetError, diagrams};
use rstest::rstest;
use typst::Features;
use typst::layout::{Frame, FrameItem};
use typst::syntax::Source;
use typst_layout::PagedDocument;

use crate::fixture::{Failure, file_id, fonts_store, memory_project};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn mermaid_request() -> Result<SvgRequest, Failure> {
    let control = OperationControl::new();
    Ok(diagrams::svg_request(&fonts_store(), ["DejaVu Sans Mono", "Libertinus Serif"], SvgRequest::default(), NativeFontLimits::default(), &control)?)
}

#[rstest]
#[case::non_mermaid("```rust\nfn ignored() {}\n```", vec![])]
#[case::multiple("```mermaid\ngraph LR\nA --> B\n```\n\n```mermaid\ngraph TD\nC --> D\n```", vec!["graph LR\nA --> B", "graph TD\nC --> D"])]
fn blocks_extracts_dedented_mermaid_in_source_order(#[case] text: &str, #[case] expected: Vec<&str>) -> Result<(), Failure> {
    let source = Source::new(file_id("main.typ")?, text.to_owned());
    let extracted = diagrams::blocks(&source);
    assert_eq!(extracted.into_iter().map(|(_, block)| block).collect::<Vec<_>>(), expected);
    Ok(())
}

fn flat_items(frame: &Frame) -> Vec<&FrameItem> {
    frame
        .items()
        .flat_map(|(_, item)| match item {
            FrameItem::Group(group) => flat_items(&group.frame),
            FrameItem::Text(_) | FrameItem::Shape(..) | FrameItem::Image(..) | FrameItem::Link(..) | FrameItem::Tag(_) => vec![item],
        })
        .collect()
}

#[test]
fn compile_renders_indented_imported_and_read_mermaid_blocks_but_keeps_invalid_raw() -> Result<(), Failure> {
    let main_src = "\
#import \"main.mermaid.typ\": mermaid
#import \"child.typ\": child_chart
#show: mermaid

#let wrapper() = [
  ```mermaid
  sequenceDiagram
    IndentedA->>IndentedB: Ping
  ```
]

#wrapper()
#child_chart()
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
";
    let chart = "sequenceDiagram\nMmdOne->>MmdTwo: Read";
    let mut project = memory_project("main.typ", &[("main.typ", main_src), ("child.typ", child_src), ("chart.mmd", chart)], Features::default())?;
    let renderer = Renderer::new();
    let request = mermaid_request()?;
    let control = OperationControl::new();

    let compilation = diagrams::compile::<PagedDocument, _>(&mut project, &renderer, &request, &control);
    let warned = compilation.output?;
    assert_eq!(compilation.evidence.len(), 3, "main, imported Typst and external Mermaid each rendered");
    let items = warned.output.pages().iter().flat_map(|page| flat_items(&page.frame)).collect::<Vec<_>>();
    let alts = items
        .iter()
        .filter_map(|item| match item {
            FrameItem::Image(image, ..) => image.alt(),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(alts, vec!["sequenceDiagram\n  IndentedA->>IndentedB: Ping", "sequenceDiagram\n  ChildTop->>ChildBottom: Done", chart]);
    let text = items
        .iter()
        .filter_map(|item| match item {
            FrameItem::Text(text) => Some(text.text.as_str()),
            _ => None,
        })
        .collect::<String>();
    assert!(text.contains("totally_invalid_mermaid_keyword ???"), "invalid Mermaid must remain raw, got {text}");
    assert_matches!(compilation.errors.as_slice(), [TypesetError::Diagram { path, source }]
        if path.get_without_slash().starts_with("main.") && matches!(source.as_ref(), RenderError::Parse(_) | RenderError::NoDiagram));
    Ok(())
}
