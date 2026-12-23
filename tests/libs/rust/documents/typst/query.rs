use core::assert_matches;

use rasm_typst::TypstError;
use rasm_typst::compilation::{compile, query, query_iter, selector};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use typst::Features;
use typst_layout::PagedDocument;
use validated::Validated;

use crate::errors::Failure;
use crate::fixture::{project, project_at};

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
enum Mode {
    Draft,
    Issued { revision: u32 },
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
struct Payload {
    tag: String,
    values: Vec<i64>,
    active: bool,
    mode: Mode,
}

#[derive(Debug, Deserialize)]
struct StrictNumber {
    #[serde(rename = "count")]
    _count: i64,
}

#[derive(Debug, Eq, PartialEq, Deserialize)]
struct QueriedHeading {
    func: String,
    depth: i64,
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::unit_variant(Mode::Draft)]
#[case::record_variant(Mode::Issued { revision: 7 })]
fn labelled_metadata_round_trips_input_records(#[case] mode: Mode) -> Result<(), Failure> {
    let source = "#metadata(sys.inputs) <payload>\n#metadata(42) <ignored>";
    let mut project = project(source)?;
    let payload = Payload { tag: "spec".to_owned(), values: vec![3, 1, 4], active: true, mode };
    project.set_inputs(&payload)?;
    let warned = compile::<PagedDocument>(&project)?;
    let items = query::<PagedDocument, Payload>(&warned.output, &selector(&project, "<payload>")?).ok()?;
    assert_eq!(items.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), [payload]);
    Ok(())
}

#[test]
fn query_preserves_binary_metadata_not_its_display_representation() -> Result<(), Failure> {
    let source = "#metadata(bytes((1, 2, 3, 255))) <raw>\n";
    let matches = {
        let project = project_at("bytes.typ", source, Features::default())?;
        let wanted = selector(&project, "<raw>")?;
        query_iter::<_, Vec<u8>>(&compile::<PagedDocument>(&project)?.output, &wanted)
    };
    let values = matches.map(|item| item.map(|(_, value)| value)).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(values, [[1_u8, 2, 3, 255]]);
    Ok(())
}

#[test]
fn query_accumulates_decode_failures_with_element_indices_and_field_path() -> Result<(), Failure> {
    let source = "#metadata((count: \"bad-0\")) <num>\n#metadata((count: 80)) <num>\n#metadata((count: false)) <num>\n";
    let project = project(source)?;
    let warned = compile::<PagedDocument>(&project)?;
    let wanted = selector(&project, "<num>")?;
    assert_matches!(
        query::<PagedDocument, StrictNumber>(&warned.output, &wanted),
        Validated::Fail(errors) if matches!(errors.iter().as_slice(), [
            TypstError::Deserialize { element: Some(0), source: first },
            TypstError::Deserialize { element: Some(2), source: last },
        ] if first.path().to_string() == "count" && last.path().to_string() == "count")
    );
    Ok(())
}

#[test]
fn query_decodes_content_fields_by_name_and_retains_document_order() -> Result<(), Failure> {
    let source = "= Section One\n== Subsection Two\n";
    let project = project(source)?;
    let warned = compile::<PagedDocument>(&project)?;
    let headings = query::<PagedDocument, QueriedHeading>(&warned.output, &selector(&project, "heading")?).ok()?;
    assert_eq!(headings.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), [QueriedHeading { func: "heading".into(), depth: 1 }, QueriedHeading { func: "heading".into(), depth: 2 }]);
    Ok(())
}
