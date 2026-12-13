use core::sync::atomic::{AtomicUsize, Ordering};
use std::assert_matches;
use std::io::Cursor;
use std::sync::Arc;

use acadrust::classes::arch::ArchObject;
use acadrust::objects::ObjectType;
use acadrust::{AuditIssueCode, AuditLocation, DwgReadOptions, EntityType, Handle, Line, Vector3};
use rasm_dwg::{CadError, Format, Operation, Reading, read, write};
use rstest::rstest;

use crate::{Failure, Missing, mm_doc};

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
    let signature = match format {
        Format::Dwg => b"AC1032".as_slice(),
        Format::BinaryDxf => b"AutoCAD Binary DXF\r\n\x1a\0".as_slice(),
        Format::Dxf => b"  0\r\nSECTION".as_slice(),
    };
    assert!(bytes.starts_with(signature), "{format} header: {:?}", &bytes[..bytes.len().min(32)]);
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
    let lines: Vec<_> = outcome
        .document
        .entities()
        .filter_map(|entity| match entity {
            EntityType::Line(line) => Some(line),
            _ => None,
        })
        .collect();
    assert_eq!(lines.len(), 1, "format {format}");
    assert!((lines[0].start - Vector3::new(1.0, 2.0, 0.0)).length() < 1.0e-9);
    assert!((lines[0].end - Vector3::new(10.0, 20.0, 0.0)).length() < 1.0e-9);
    assert_eq!(ticks.load(Ordering::Relaxed) > 0, format == Format::Dwg, "progress callback for {format}");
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
    let handle = doc.add_entity(EntityType::Line(line))?;
    let mut sink = Cursor::new(Vec::new());
    let location = AuditLocation::Reference { owner: handle, target: Handle::NULL };
    let refused = write(&doc, Format::Dxf, |issue| issue.location == location && issue.code == AuditIssueCode::DanglingReference, &mut sink);
    let issues = match refused.err().ok_or(Failure::Missing(Missing::SelectedAuditRefusal))? {
        CadError::Audit { issues } => Ok(issues),
        error @ (CadError::Drawing { .. } | CadError::Unit { .. } | CadError::Omitted { .. } | CadError::Refused { .. } | CadError::Geometry { .. }) => Err(error),
    }?;
    assert_eq!(issues.len().get(), 1);
    assert_eq!(issues.first().location, location);
    assert_eq!(issues.first().code, AuditIssueCode::DanglingReference);
    assert_eq!(sink.get_ref(), &Vec::<u8>::new());
    write(&doc, Format::Dxf, |_| false, &mut sink)?;
    let reloaded = read(Cursor::new(sink.into_inner()), Reading { options: DwgReadOptions::default(), .. })?.document;
    assert_matches!(reloaded.get_entity(handle), Some(EntityType::Line(recovered)) if recovered.start == Vector3::ZERO && recovered.end == Vector3::new(5.0, 0.0, 0.0));
    Ok(())
}

#[rstest]
#[case::ascii_dxf(Format::Dxf)]
#[case::binary_dxf(Format::BinaryDxf)]
fn write_refuses_dropping_architecture_objects(#[case] format: Format) -> Result<(), Failure> {
    let mut doc = mm_doc();
    let handle = doc.allocate_handle();
    doc.objects.insert(handle, ObjectType::Arch(ArchObject::new("AEC_WALL_STYLE", handle, Handle::NULL)));
    let mut sink = Cursor::new(Vec::new());
    let result = write(&doc, format, |_| false, &mut sink);
    let records = match result.err().ok_or(Failure::Missing(Missing::OmittedArchitectureRecordRefusal))? {
        CadError::Omitted { records } => Ok(records),
        error @ (CadError::Drawing { .. } | CadError::Unit { .. } | CadError::Audit { .. } | CadError::Refused { .. } | CadError::Geometry { .. }) => Err(error),
    }?;
    assert_eq!(records.len().get(), 1);
    assert_eq!(records.first().handle, handle);
    assert_eq!(records.first().name, "AEC_WALL_STYLE");
    assert_eq!(sink.get_ref(), &Vec::<u8>::new());
    Ok(())
}
