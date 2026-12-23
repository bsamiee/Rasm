use core::borrow::Borrow;
use core::iter;
use core::num::TryFromIntError;

use arrow::array::{AsArray as _, BooleanArray};
use arrow::datatypes::{DataType, Fields, Schema};
use arrow::error::ArrowError;
use arrow_array::{RecordBatch, RecordBatchOptions};
use arrow_schema::extension::Uuid;
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use futures_core::{Stream, TryStream};
use itertools::{Itertools as _, process_results};
use newtype_uuid::{TypedUuid, TypedUuidKind};
use parquet::arrow::arrow_reader::{ArrowPredicateFn, RowFilter, RowSelection, RowSelector};
use parquet::arrow::arrow_writer::ArrowWriterOptions;
use parquet::arrow::async_reader::AsyncFileReader;
use parquet::arrow::async_writer::AsyncFileWriter;
use parquet::arrow::{ArrowSchemaConverter, AsyncArrowWriter, ParquetRecordBatchStreamBuilder, ProjectionMask, is_virtual_column, parquet_column};
use parquet::basic::{LogicalType, SortOrder, Type};
use parquet::bloom_filter::Sbbf;
use parquet::errors::ParquetError;
use parquet::file::metadata::ParquetMetaData;
use parquet::file::page_index::column_index::ColumnIndexMetaData;
use parquet::file::page_index::offset_index::OffsetIndexMetaData;
use parquet::file::properties::{DEFAULT_COERCE_TYPES, WriterProperties};
use parquet::file::statistics::Statistics;
use parquet::schema::types::SchemaDescriptor;
use serde_arrow::{ArrayBuilder, Deserializer};
use serde_core::Serialize;
use serde_core::de::DeserializeOwned;

use crate::records::{Projection, cast};
use crate::{Record, RecordError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default)]
pub struct Scan {
    pub row_groups: Option<Vec<usize>> = None,
    pub selection: Option<RowSelection> = None,
    pub filter: Option<RowFilter> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WRITING]

pub fn properties(schema: &Schema, settings: Option<&WriterProperties>) -> Result<WriterProperties, RecordError> {
    match settings {
        Some(settings) => Ok(settings.clone()),
        None => defaults(schema).map(|(_, properties)| properties).map_err(RecordError::from),
    }
}

pub async fn write<T, W, S, E>(async_writer: W, rows: S, settings: Option<&WriterProperties>) -> Result<ParquetMetaData, E>
where
    T: Record + Serialize,
    W: AsyncFileWriter,
    S: TryStream<Ok: Borrow<[T]>, Error = E>,
    E: From<RecordError>,
{
    let schema = T::schema();
    let writer_options = match settings {
        Some(settings) => ArrowWriterOptions::new().with_properties(settings.clone()),
        None => {
            let (parquet, properties) = defaults(&schema).map_err(RecordError::from)?;
            ArrowWriterOptions::new().with_properties(properties).with_parquet_schema(parquet)
        }
    };
    let mut output = AsyncArrowWriter::try_new_with_options(async_writer, schema.clone(), writer_options).map_err(RecordError::from)?;
    let mut builder = ArrayBuilder::from_arrow(schema.fields()).map_err(RecordError::from)?;
    rows.try_fold((&mut output, &mut builder), async |(writer, arrays), chunk| {
        let chunk: &[T] = chunk.borrow();
        arrays.reserve(chunk.len());
        arrays.extend(chunk).map_err(RecordError::from)?;
        let options = RecordBatchOptions::new().with_row_count(Some(chunk.len()));
        let batch = RecordBatch::try_new_with_options(schema.clone(), arrays.to_arrow().map_err(RecordError::from)?, &options).map_err(RecordError::from)?;
        writer.write(&batch).await.map_err(RecordError::from)?;
        Ok((writer, arrays))
    })
    .await?;
    output.close().await.map_err(|source| E::from(RecordError::from(source)))
}

fn defaults(schema: &Schema) -> Result<(SchemaDescriptor, WriterProperties), ParquetError> {
    let parquet = ArrowSchemaConverter::new().with_coerce_types(DEFAULT_COERCE_TYPES).convert(schema)?;
    let properties = parquet
        .columns()
        .iter()
        .filter(|column| column.logical_type_ref() == Some(&LogicalType::Uuid))
        .fold(WriterProperties::builder(), |builder, column| builder.set_column_bloom_filter_enabled(column.path().clone(), true))
        .build();
    Ok((parquet, properties))
}

// --- [READING]

pub fn read<T, R>(builder: ParquetRecordBatchStreamBuilder<R>) -> Result<impl Stream<Item = Result<Vec<T>, RecordError>>, RecordError>
where
    T: Record + DeserializeOwned,
    R: AsyncFileReader + Unpin + 'static,
{
    read_schema(builder, T::schema().fields())
}

fn read_schema<T, R>(builder: ParquetRecordBatchStreamBuilder<R>, fields: &Fields) -> Result<impl Stream<Item = Result<Vec<T>, RecordError>> + use<T, R>, RecordError>
where
    T: DeserializeOwned,
    R: AsyncFileReader + Unpin + 'static,
{
    let source = builder.schema();
    let projection = Projection::new(fields, source);
    let empty = projection.columns(None)?;
    Deserializer::from_arrow(fields, &empty)?;
    let descriptor = builder.parquet_schema();
    let roots = projection.positions();
    let mask = match roots.clone().find(|&index| is_virtual_column(source.field(index))) {
        Some(_) => ProjectionMask::all(),
        None => ProjectionMask::roots(descriptor, roots),
    };
    let stream = builder.with_projection(mask).build()?;
    let projected = Projection::new(fields, stream.schema());
    Ok(stream.map(move |batch| projected.decode(&batch?)))
}

// --- [KEY_LOOKUP]

pub async fn lookup<T, R, K, I>(builder: ParquetRecordBatchStreamBuilder<R>, scan: Scan, name: &str, keys: I) -> Result<impl Stream<Item = Result<Vec<T>, RecordError>>, RecordError>
where
    T: Record + DeserializeOwned,
    R: AsyncFileReader + Unpin + 'static,
    K: TypedUuidKind,
    I: IntoIterator<Item: Borrow<TypedUuid<K>>>,
{
    let schema = T::schema();
    let field = schema.fields().find(name).map(|(_, field)| field).filter(|field| field.try_extension_type::<Uuid>().is_ok()).ok_or_else(|| RecordError::KeyColumn { column: name.to_owned() })?;
    let target = field.data_type().clone();

    let configured = match parquet_column(builder.parquet_schema(), builder.schema(), name) {
        Some((leaf, _)) => {
            let groups = scan.row_groups.unwrap_or_else(|| (0..builder.metadata().num_row_groups()).collect());
            let mut keys = keys.into_iter().map(|key| *key.borrow().as_bytes()).collect::<Vec<_>>();
            keys.sort_unstable();
            keys.dedup();
            let (reader, selection) = prune(builder, leaf, &target, &groups, &keys).await?;
            let selection = match scan.selection {
                Some(caller) => caller.intersection(&selection),
                None => selection,
            };
            let predicate = ArrowPredicateFn::new(ProjectionMask::leaves(reader.parquet_schema(), [leaf]), move |batch: RecordBatch| matching_keys(&batch, &target, &keys));
            let mut predicates = scan.filter.map_or_default(RowFilter::into_predicates);
            predicates.insert(0, Box::new(predicate));
            reader.with_row_groups(groups).with_row_selection(selection).with_row_filter(RowFilter::new(predicates))
        }
        None => builder.with_row_groups(Vec::new()).with_row_selection(RowSelection::from(Vec::new())),
    };
    read_schema(configured, schema.fields())
}

fn matching_keys(batch: &RecordBatch, target: &DataType, keys: &[uuid::Bytes]) -> Result<BooleanArray, ArrowError> {
    let column = cast(batch.column(0), target)?;
    Ok(BooleanArray::from_unary(column.as_fixed_size_binary(), |key| keys.binary_search_by(|wanted| wanted.as_slice().cmp(key)).is_ok()))
}

async fn prune<R>(
    builder: ParquetRecordBatchStreamBuilder<R>,
    leaf: usize,
    target: &DataType,
    groups: &[usize],
    keys: &[uuid::Bytes],
) -> Result<(ParquetRecordBatchStreamBuilder<R>, RowSelection), ParquetError>
where
    R: AsyncFileReader + 'static,
{
    let metadata = builder.metadata().clone();
    let column = builder.parquet_schema().column(leaf);
    let prunable = column.physical_type() == Type::FIXED_LEN_BYTE_ARRAY && *target == DataType::FixedSizeBinary(column.type_length());
    let ordered = prunable && metadata.file_metadata().column_order(leaf).sort_order() == SortOrder::UNSIGNED;

    let (reader, selected) = stream::iter(groups.iter().copied().map(Ok::<_, ParquetError>))
        .try_fold((builder, Vec::new()), async |(mut reader, mut selected), group| {
            let row_group = metadata.row_groups().get(group).ok_or(ParquetError::IndexOutOfBound(group, metadata.num_row_groups()))?;
            let rows = row_group.num_rows();
            let bounds = match row_group.column(leaf).statistics() {
                Some(stats @ Statistics::FixedLenByteArray(_)) if ordered && !stats.is_min_max_deprecated() => [stats.min_bytes_opt(), stats.max_bytes_opt()],
                _ => [None, None],
            };
            let candidates = bounded(keys, bounds);
            let bloom = OptionFuture::from((prunable && !candidates.is_empty()).then(|| reader.get_row_group_column_bloom_filter(group, leaf))).await.transpose()?.flatten();
            let kept = may_contain(candidates, bloom.as_ref());
            let pages = metadata.page_index().filter(|_| kept && ordered).and_then(|pages| pages.column_index(group, leaf).zip(pages.offset_index(group, leaf)));
            match pages.and_then(|(stats, offsets)| page_selectors(rows, stats, offsets, candidates, bloom.as_ref())) {
                Some(selectors) => process_results(selectors, |available| selected.extend(available))?,
                None => selected.push(RowSelector { row_count: usize::try_from(rows)?, skip: !kept }),
            }
            Ok((reader, selected))
        })
        .await?;
    Ok((reader, RowSelection::from(selected)))
}

fn page_selectors<'scan>(
    rows: i64,
    stats: &'scan ColumnIndexMetaData,
    offsets: &'scan OffsetIndexMetaData,
    keys: &'scan [uuid::Bytes],
    bloom: Option<&'scan Sbbf>,
) -> Option<impl Iterator<Item = Result<RowSelector, TryFromIntError>>> {
    let locations = offsets.page_locations();
    let page_rows = locations.iter().map(|page| page.first_row_index);
    match stats {
        ColumnIndexMetaData::FIXED_LEN_BYTE_ARRAY(stats) => match usize::try_from(stats.num_pages()) {
            Ok(count) if count == locations.len() && page_rows.clone().next() == Some(0) && page_rows.clone().next_back().is_some_and(|end| end < rows) && page_rows.clone().is_sorted() => {
                let ends = page_rows.chain(iter::once(rows));
                Some(ends.tuple_windows().enumerate().map(move |(page, (start, end))| {
                    let matches = bounded(keys, [stats.min_value(page), stats.max_value(page)]);
                    let skip = stats.is_null_page(page) || !may_contain(matches, bloom);
                    Ok(RowSelector { row_count: usize::try_from(end - start)?, skip })
                }))
            }
            Ok(_) | Err(TryFromIntError { .. }) => None,
        },
        _ => None,
    }
}

fn may_contain(keys: &[uuid::Bytes], bloom: Option<&Sbbf>) -> bool {
    match bloom {
        Some(bloom) => keys.iter().any(|key| bloom.check(key.as_slice())),
        None => !keys.is_empty(),
    }
}

fn bounded<'keys>(keys: &'keys [uuid::Bytes], bounds: [Option<&[u8]>; 2]) -> &'keys [uuid::Bytes] {
    let [min, max] = bounds.map(|bound| bound.filter(|bytes| bytes.len() == size_of::<uuid::Bytes>()));
    match (min, max) {
        (Some(min), Some(max)) if min > max => keys,
        _ => {
            let start = min.map_or(0, |min| keys.partition_point(|key| key.as_slice() < min));
            let tail = &keys[start..];
            &tail[..max.map_or(tail.len(), |max| tail.partition_point(|key| key.as_slice() <= max))]
        }
    }
}
