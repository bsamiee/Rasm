use std::assert_matches;
use std::io::Cursor;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use acadrust::{DwgReadOptions, EntityType, Line, Vector3};
use rasm_dwg::{CadError, Format, Operation, Reading, read, write};
use rstest::rstest;

use crate::{Failure, mm_doc};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::ascii_dxf(Format::Dxf)]
#[case::binary_dxf(Format::BinaryDxf)]
#[case::dwg(Format::Dwg)]
fn write_and_read_roundtrip_across_all_three_cad_formats(#[case] format: Format) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Line(Line::from_coords(1.0, 2.0, 0.0, 10.0, 20.0, 0.0)))?;
    let mut buffer = Cursor::new(Vec::new());
    write(&doc, format, |_| false, &mut buffer)?;
    let bytes = buffer.into_inner();
    if format == Format::Dwg {
        assert!(bytes.starts_with(b"AC"), "DWG must start with AC signature");
    }
    let ticks = Arc::new(AtomicUsize::new(0));
    let counter = Arc::clone(&ticks);
    let outcome = read(
        Cursor::new(bytes),
        Reading {
            options: DwgReadOptions::default(),
            progress: Some(Arc::new(move |_| {
                counter.fetch_add(1, Ordering::Relaxed);
            })),
            ..
        },
    )?;
    let lines: Vec<_> = outcome.document.entities().filter_map(|e| match e {
        EntityType::Line(line) => Some(line),
        _ => None,
    }).collect();
    assert_eq!(lines.len(), 1, "format {format}");
    assert!((lines[0].start - Vector3::new(1.0, 2.0, 0.0)).length() < 1e-9);
    assert!((lines[0].end - Vector3::new(10.0, 20.0, 0.0)).length() < 1e-9);
    if format == Format::Dwg {
        assert!(ticks.load(Ordering::Relaxed) > 0, "DWG read should invoke progress callback");
    }
    Ok(())
}

#[rstest]
#[case::empty(&[])]
#[case::one_byte(b"A")]
#[case::truncated_dwg(b"AC1032")]
#[case::garbage_dxf(b"NOT_A_VALID_DXF_STREAM")]
fn truncated_or_corrupt_streams_fail_with_read_operation(#[case] bytes: &[u8]) {
    let got = read(Cursor::new(bytes.to_vec()), Reading { options: DwgReadOptions::default(), .. });
    assert_matches!(got, Err(CadError::Drawing { operation: Operation::Read, .. }), "bytes len {}", bytes.len());
}

#[test]
fn write_honors_caller_audit_refusal_predicate() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut line = Line::from_coords(0.0, 0.0, 0.0, 5.0, 0.0, 0.0);
    line.common.layer = "MISSING_LAYER_AUDIT".to_owned();
    doc.add_entity(EntityType::Line(line))?;
    let audit = doc.audit();
    assert!(!audit.issues.is_empty(), "fixture must trigger at least one audit issue");
    let refused = write(&doc, Format::Dxf, |_| true, Cursor::new(Vec::new()));
    assert_matches!(refused, Err(CadError::Audit { .. }));
    write(&doc, Format::Dxf, |_| false, Cursor::new(Vec::new()))?;
    Ok(())
}
