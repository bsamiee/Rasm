use core::assert_matches;
use core::convert::identity;

use merman::svg::export::NativeFontLimits;
use merman::{OperationControl, RenderError, Renderer, SvgRequest};
use rasm_typst::{TypstError, diagrams};
use rayon::iter::{Either, IntoParallelRefIterator as _, ParallelIterator as _, walk_tree_prefix};
use rstest::rstest;
use typst::foundations::Bytes;
use typst::layout::FrameItem;
use typst::syntax::Source;
use typst_layout::PagedDocument;

use crate::errors::Failure;
use crate::fixture::{file_id, project};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::non_mermaid("```rust\nfn ignored() {}\n```", &[])]
#[case::multiple("```mermaid\ngraph LR\nA --> B\n```\n\n```mermaid\ngraph TD\nC --> D\n```", &["graph LR\nA --> B", "graph TD\nC --> D"])]
fn blocks_extracts_dedented_mermaid_in_source_order(#[case] text: &str, #[case] expected: &[&str]) -> Result<(), Failure> {
    let source = Source::new(file_id("main.typ")?, text.to_owned());
    let extracted = diagrams::blocks(&source);
    assert_eq!(extracted.into_iter().map(|(_, block)| block).collect::<Vec<_>>(), expected);
    Ok(())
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
    let mut project = project(main_src)?;
    project.files.loader_mut().overlay.extend([(file_id("child.typ")?, Bytes::from_string(child_src)), (file_id("chart.mmd")?, Bytes::from_string(chart))]);
    let renderer = Renderer::new();
    let control = OperationControl::new();
    let request = diagrams::svg_request(&project.fonts, ["DejaVu Sans Mono", "Libertinus Serif"], SvgRequest::default(), NativeFontLimits::default(), &control)?;

    let compilation = diagrams::compile::<PagedDocument, _>(&mut project, &renderer, &request, &control);
    let warned = compilation.output?;
    assert_eq!(compilation.evidence.len(), 3, "main, imported Typst and external Mermaid each rendered");
    let (alts, text): (Vec<_>, String) = warned
        .output
        .pages()
        .par_iter()
        .flat_map_iter(|page| page.frame.items().map(|(_, item)| item))
        .flat_map(|root| {
            walk_tree_prefix(root, |&item| {
                match item {
                    FrameItem::Group(group) => Some(group.frame.items()),
                    _ => None,
                }
                .into_iter()
                .flatten()
                .map(|(_, child)| child)
            })
        })
        .filter_map(|item| match item {
            FrameItem::Image(image, ..) => image.alt().map(Either::Left),
            FrameItem::Text(text) => Some(Either::Right(text.text.as_str())),
            _ => None,
        })
        .partition_map(identity);
    assert_eq!(alts, ["sequenceDiagram\n  IndentedA->>IndentedB: Ping", "sequenceDiagram\n  ChildTop->>ChildBottom: Done", chart]);
    assert!(text.contains("totally_invalid_mermaid_keyword ???"), "invalid Mermaid must remain raw, got {text}");
    assert_matches!(compilation.errors.as_slice(), [TypstError::Diagram { path, source }]
        if path.get_without_slash().starts_with("main.") && matches!(source.as_ref(), RenderError::Parse(_) | RenderError::NoDiagram));
    Ok(())
}
