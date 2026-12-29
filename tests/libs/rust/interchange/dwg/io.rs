use core::panic::Location;
use core::sync::atomic::{AtomicBool, Ordering};
use std::assert_matches;
use std::io::Cursor;
use std::sync::Arc;

use acadrust::classes::ToolsetObject;
use acadrust::objects::ObjectType;
use acadrust::{AuditIssueCode, AuditLocation, CadDocument, DwgReadOptions, EntityType, Handle, Line, Vector3};
use rasm_dwg::{CadError, Format, Operation, Reading};
use rstest::rstest;

use crate::{Failure, drawing, exact_count, mm_doc};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn roundtrip(format: Format, doc: &CadDocument) -> Result<CadDocument, CadError> { reading().read(Cursor::new(encode(format, doc)?)).map(|outcome| outcome.document) }

fn encode(format: Format, doc: &CadDocument) -> Result<Vec<u8>, CadError> {
    let mut buffer = Cursor::new(Vec::new());
    format.write(doc, |_| false, &mut buffer).map(|()| buffer.into_inner())
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn reading() -> Reading { Reading { options: DwgReadOptions::default(), .. } }

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::ascii_dxf(Format::Dxf)]
#[case::binary_dxf(Format::BinaryDxf)]
#[case::dwg(Format::Dwg)]
fn write_and_read_roundtrip_across_all_three_cad_formats(#[case] format: Format) -> Result<(), Failure> {
    let (start, end) = (Vector3::new(1.0, 2.0, 0.0), Vector3::new(10.0, 20.0, 0.0));
    let doc = drawing(EntityType::Line(Line::from_points(start, end)))?;
    let bytes = encode(format, &doc)?;
    let signature = match format {
        Format::Dwg => b"AC1032".as_slice(),
        Format::BinaryDxf => b"AutoCAD Binary DXF\r\n\x1a\0".as_slice(),
        Format::Dxf => b"  0\r\nSECTION".as_slice(),
    };
    assert!(bytes.starts_with(signature), "{format} header: {:?}", &bytes[..bytes.len().min(32)]);
    let progressed = Arc::new(AtomicBool::new(false));
    let observed = progressed.clone();
    let outcome = Reading { progress: Some(Arc::new(move |_| observed.store(true, Ordering::Relaxed))), ..reading() }.read(Cursor::new(bytes))?;
    let lines = outcome.document.entities().filter_map(|entity| match entity {
        EntityType::Line(line) => Some(line),
        _ => None,
    });
    let [line] = exact_count(lines)?;
    assert!((line.start - start).length() < 1.0e-9);
    assert!((line.end - end).length() < 1.0e-9);
    assert_eq!(progressed.load(Ordering::Relaxed), format == Format::Dwg, "progress callback for {format}");
    Ok(())
}

#[rstest]
#[case::empty(&[])]
#[case::one_byte(b"A")]
#[case::truncated_dwg(b"AC1032")]
#[case::garbage_dxf(b"NOT_A_VALID_DXF_STREAM")]
fn truncated_or_corrupt_streams_fail_with_read_operation(#[case] bytes: &'static [u8]) {
    let got = reading().read(Cursor::new(bytes));
    assert_matches!(got, Err(CadError::Drawing { operation: Operation::Read, .. }), "bytes len {}", bytes.len());
}

#[test]
fn write_honors_caller_audit_refusal_predicate() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mut line = Line::from_coords(0.0, 0.0, 0.0, 5.0, 0.0, 0.0);
    line.common.layer = "MISSING_LAYER_AUDIT".to_owned();
    let handle = doc.add_entity(EntityType::Line(line))?;
    let mut sink = Cursor::new(Vec::new());
    let location = AuditLocation::Reference { owner: handle, target: Handle::NULL };
    let refused = Format::Dxf.write(&doc, |issue| issue.location == location && issue.code == AuditIssueCode::DanglingReference, &mut sink);
    let issues = match refused.err().ok_or(Location::caller())? {
        CadError::Audit { issues } => Ok(issues),
        error => Err(error),
    }?;
    assert_eq!(issues.len().get(), 1);
    assert_eq!(issues.first().location, location);
    assert_eq!(issues.first().code, AuditIssueCode::DanglingReference);
    assert_eq!(sink.get_ref().as_slice(), b"");
    Format::Dxf.write(&doc, |_| false, &mut sink)?;
    let reloaded = reading().read(Cursor::new(sink.into_inner()))?.document;
    assert_matches!(reloaded.get_entity(handle), Some(EntityType::Line(recovered)) if recovered.start == Vector3::ZERO && recovered.end == Vector3::new(5.0, 0.0, 0.0));
    Ok(())
}

#[rstest]
#[case::ascii_dxf(Format::Dxf)]
#[case::binary_dxf(Format::BinaryDxf)]
fn write_refuses_dropping_architecture_objects(#[case] format: Format) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let handle = doc.allocate_handle();
    let name = "AEC_WALL_STYLE";
    doc.objects.insert(handle, ObjectType::Arch(ToolsetObject::new(name, handle, Handle::NULL)));
    let mut sink = Cursor::new(Vec::new());
    let result = format.write(&doc, |_| false, &mut sink);
    let records = match result.err().ok_or(Location::caller())? {
        CadError::Omitted { records } => Ok(records),
        error => Err(error),
    }?;
    assert_eq!(records.len().get(), 1);
    assert_eq!(records.first().handle, handle);
    assert_eq!(records.first().name, name);
    assert_eq!(sink.get_ref().as_slice(), b"");
    Ok(())
}
