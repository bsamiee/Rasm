use core::assert_matches;

use rasm_typst::{TypesetError, compile, query, selector, set_inputs};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use typst::Features;
use typst_layout::PagedDocument;
use validated::Validated;

use crate::fixture::{Failure, memory_project};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Eq, PartialEq, Serialize, Deserialize)]
enum Mode {
    Draft,
    Issued { revision: u32 },
}

#[derive(Debug, Clone, Eq, PartialEq, Serialize, Deserialize)]
struct Payload {
    tag: String,
    values: Vec<i64>,
    active: bool,
    mode: Mode,
}

#[derive(Debug, Eq, PartialEq, Deserialize)]
struct QueriedHeading {
    func: String,
    depth: i64,
}

#[derive(Debug, Deserialize)]
struct StrictNumber {
    #[serde(rename = "count")]
    _count: i64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::unit_variant(Mode::Draft)]
#[case::record_variant(Mode::Issued { revision: 7 })]
fn labelled_metadata_round_trips_input_records(#[case] mode: Mode) -> Result<(), Failure> {
    let source = "#metadata(sys.inputs) <payload>\n#metadata(42) <ignored>";
    let mut project = memory_project("main.typ", &[("main.typ", source)], Features::default())?;
    let payload = Payload { tag: "spec".to_owned(), values: vec![3, 1, 4], active: true, mode };
    set_inputs(&mut project, &payload)?;
    let warned = compile::<PagedDocument>(&project)?;
    let items = query::<PagedDocument, Payload>(&warned.output, &selector(&project, "<payload>")?).ok().map_err(Failure::Errors)?;
    assert_eq!(items.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), vec![payload]);
    Ok(())
}

#[test]
fn query_decodes_content_fields_by_name_and_retains_document_order() -> Result<(), Failure> {
    let source = "= Section One\n== Subsection Two\n";
    let project = memory_project("main.typ", &[("main.typ", source)], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let headings = query::<PagedDocument, QueriedHeading>(&warned.output, &selector(&project, "heading")?).ok().map_err(Failure::Errors)?;
    assert_eq!(headings.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), vec![QueriedHeading { func: "heading".into(), depth: 1 }, QueriedHeading { func: "heading".into(), depth: 2 }]);
    Ok(())
}

#[test]
fn query_preserves_binary_metadata_not_its_display_representation() -> Result<(), Failure> {
    let source = "#metadata(bytes((1, 2, 3, 255))) <raw>\n";
    let project = memory_project("bytes.typ", &[("bytes.typ", source)], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let values = query::<PagedDocument, Vec<u8>>(&warned.output, &selector(&project, "<raw>")?).ok().map_err(Failure::Errors)?;
    assert_eq!(values.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), vec![vec![1_u8, 2, 3, 255]]);
    Ok(())
}

#[test]
fn query_accumulates_decode_failures_with_element_indices_and_field_path() -> Result<(), Failure> {
    let source = "#metadata((count: \"bad-0\")) <num>\n#metadata((count: 80)) <num>\n#metadata((count: false)) <num>\n";
    let project = memory_project("main.typ", &[("main.typ", source)], Features::default())?;
    let warned = compile::<PagedDocument>(&project)?;
    let wanted = selector(&project, "<num>")?;
    assert_matches!(
        query::<PagedDocument, StrictNumber>(&warned.output, &wanted),
        Validated::Fail(errors)
            if errors.len().get() == 2
                && matches!(errors.first(), TypesetError::Deserialize { element: Some(0), source: error } if error.path().to_string() == "count")
                && matches!(errors.last(), TypesetError::Deserialize { element: Some(2), source: error } if error.path().to_string() == "count")
    );
    Ok(())
}
