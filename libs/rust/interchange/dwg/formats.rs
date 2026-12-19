use std::io::{Read, Seek, Write};
use std::sync::Arc;

use acadrust::{AuditIssue, CadDocument, DwgReadOptions, DwgReader, DwgWriter, DxfError, DxfReader, DxfReaderConfiguration, DxfWriter, ReadOutcome};
use derive_where::derive_where;
use nonempty_collections::NEVec;

use crate::{CadError, Operation};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Format {
    #[display("DXF")]
    Dxf,
    #[display("binary DXF")]
    BinaryDxf,
    #[display("DWG")]
    Dwg,
}

impl Format {
    pub fn write<W>(self, document: &CadDocument, refused: impl Fn(&AuditIssue) -> bool, sink: W) -> Result<(), CadError>
    where W: Write + Seek {
        NEVec::try_from_vec(document.audit().issues.into_iter().filter(refused).collect()).map_or(Ok(()), |issues| Err(CadError::Audit { issues }))?;
        let drawing = |source| CadError::Drawing { operation: Operation::Write(self), source };
        let dxf = |writer: DxfWriter<'_>, target: W| {
            let writer = writer.with_version(document.version);
            match NEVec::try_from_vec(writer.omitted_architecture_records()) {
                Some(records) => Err(CadError::Omitted { records }),
                None => writer.write_to_writer(target).map_err(drawing),
            }
        };
        match self {
            Self::Dxf => dxf(DxfWriter::new(document), sink),
            Self::BinaryDxf => dxf(DxfWriter::new_binary(document), sink),
            Self::Dwg => DwgWriter::write_to_writer(sink, document).map_err(drawing),
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
#[derive_where(Debug)]
pub struct Reading {
    pub options: DwgReadOptions,
    pub default_encoding: Option<String> = None,
    #[derive_where(skip(Debug))]
    pub progress: Option<Arc<dyn Fn(u16) + Send + Sync>> = None,
}

impl Reading {
    pub fn read<R>(self, mut stream: R) -> Result<ReadOutcome, CadError>
    where R: Read + Seek + 'static {
        let Self { options, default_encoding, progress } = self;
        let drawing = |source| CadError::Drawing { operation: Operation::Read, source };
        let mut signature = [0_u8; 2];
        stream.read_exact(&mut signature).and_then(|()| stream.rewind()).map_err(|source| drawing(DxfError::from(source)))?;
        match signature {
            [b'A', b'C'] => {
                let reader = DwgReader::from_stream_with_options(stream, options);
                match default_encoding {
                    Some(encoding) => reader.with_r12_code_page(encoding),
                    None => Ok(reader),
                }
                .and_then(|mut reader| {
                    progress.into_iter().for_each(|progress| reader.set_progress_callback(progress));
                    reader.read_with_stats()
                })
            }
            _ => DxfReader::from_reader(stream).and_then(|reader| reader.with_configuration(DxfReaderConfiguration { failsafe: options.failsafe, default_encoding }).read_with_stats()),
        }
        .map_err(drawing)
    }
}
