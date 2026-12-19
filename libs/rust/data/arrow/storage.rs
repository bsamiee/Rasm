use core::borrow::Borrow;
use core::iter;

use arrow::array::{AsArray as _, BooleanArray, new_empty_array};
use arrow::datatypes::{DataType, Schema, SchemaRef};
use arrow_array::{RecordBatch, RecordBatchOptions};
use arrow_schema::extension::Uuid;
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use futures_core::{Stream, TryStream};
use itertools::Itertools as _;
use newtype_uuid::{TypedUuid, TypedUuidKind};
use parquet::arrow::arrow_reader::{ArrowPredicateFn, RowFilter, RowSelection, RowSelector};
use parquet::arrow::async_reader::AsyncFileReader;
use parquet::arrow::async_writer::AsyncFileWriter;
use parquet::arrow::{ArrowSchemaConverter, AsyncArrowWriter, ParquetRecordBatchStreamBuilder, ProjectionMask, parquet_column};
use parquet::basic::{LogicalType, SortOrder, Type};
use parquet::bloom_filter::Sbbf;
use parquet::errors::ParquetError;
use parquet::file::metadata::ParquetMetaData;
use parquet::file::page_index::column_index::ColumnIndexMetaData;
use parquet::file::properties::{DEFAULT_COERCE_TYPES, WriterProperties};
use parquet::file::statistics::Statistics;
use serde_arrow::{ArrayBuilder, Deserializer};
use serde_core::Serialize;
use serde_core::de::DeserializeOwned;

use crate::records::{cast, columns, positions, rows};
use crate::{Record, RecordError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Default)]
pub struct Scan {
    pub row_groups: Option<Vec<usize>> = None,
    pub selection: Option<RowSelection> = None,
    pub filter: Option<RowFilter> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WRITES]

pub fn properties(schema: &Schema, settings: Option<&WriterProperties>) -> Result<WriterProperties, RecordError> {
    settings.cloned().map_or_else(
        || {
            Ok(ArrowSchemaConverter::new()
                .with_coerce_types(DEFAULT_COERCE_TYPES)
                .convert(schema)?
                .columns()
                .iter()
                .filter(|column| column.logical_type_ref() == Some(&LogicalType::Uuid))
                .fold(WriterProperties::builder(), |builder, column| builder.set_column_bloom_filter_enabled(column.path().clone(), true))
                .build())
        },
        Ok,
    )
}

pub async fn write<T, W, S, E>(async_writer: W, rows: S, settings: Option<&WriterProperties>) -> Result<ParquetMetaData, E>
where
    T: Record + Serialize,
    W: AsyncFileWriter,
    S: TryStream<Ok: Borrow<[T]>, Error = E>,
    E: From<RecordError>,
{
    let schema = T::schema();
    let mut output = AsyncArrowWriter::try_new(async_writer, schema.clone(), Some(properties(&schema, settings)?)).map_err(RecordError::from)?;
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

// --- [READS]

pub fn read<T, R>(builder: ParquetRecordBatchStreamBuilder<R>) -> Result<impl Stream<Item = Result<Vec<T>, RecordError>>, RecordError>
where
    T: Record + DeserializeOwned,
    R: AsyncFileReader + Unpin + 'static,
{
    read_schema(builder, T::schema())
}

fn read_schema<T, R>(builder: ParquetRecordBatchStreamBuilder<R>, schema: SchemaRef) -> Result<impl Stream<Item = Result<Vec<T>, RecordError>>, RecordError>
where
    T: DeserializeOwned,
    R: AsyncFileReader + Unpin + 'static,
{
    let source = builder.schema();
    let original = positions(schema.fields(), source.fields()).collect::<Vec<_>>();
    let empty = columns(schema.fields(), source, 0, original.iter().copied(), |index| new_empty_array(source.field(index).data_type()))?;
    Deserializer::from_arrow(schema.fields(), &empty)?;
    let roots = original.into_iter().flatten();
    let descriptor = builder.parquet_schema();
    let physical = descriptor.root_schema().get_fields().len();
    let mask = match roots.clone().max() {
        Some(index) if index >= physical => ProjectionMask::all(),
        _ => ProjectionMask::roots(descriptor, roots),
    };
    let stream = builder.with_projection(mask).build()?;
    let projected = positions(schema.fields(), stream.schema().fields()).collect::<Vec<_>>();
    Ok(stream.map(move |batch| rows(schema.fields(), &batch?, projected.iter().copied())))
}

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
    let metadata = builder.metadata().clone();
    let descriptor = metadata.file_metadata().schema_descr();
    let key_leaf = parquet_column(descriptor, builder.schema(), name).map(|(leaf, _)| leaf);
    let prunable = key_leaf.filter(|&leaf| {
        let column = descriptor.column(leaf);
        column.physical_type() == Type::FIXED_LEN_BYTE_ARRAY && target == DataType::FixedSizeBinary(column.type_length())
    });
    let ordered = prunable.is_some_and(|leaf| metadata.file_metadata().column_order(leaf).sort_order() == SortOrder::UNSIGNED);
    let pages = metadata.page_index().filter(|_| ordered);
    let groups = key_leaf.map_or_else(Vec::new, |_| scan.row_groups.unwrap_or_else(|| (0..metadata.num_row_groups()).collect()));
    let candidates = key_leaf.into_iter().flat_map(|leaf| groups.iter().map(move |&group| (group, leaf)));
    let mut keys = keys.into_iter().map(|key| *key.borrow().as_bytes()).collect::<Vec<_>>();
    keys.sort_unstable();
    keys.dedup();
    let contains = |bounds: [Option<&[u8]>; 2], bloom: Option<&Sbbf>| {
        let [min, max] = bounds.map(|bound| bound.filter(|bytes| bytes.len() == size_of::<uuid::Bytes>()));
        let start = min.map_or(0, |min| keys.partition_point(|key| key.as_slice() < min));
        keys[start..].iter().take_while(|key| max.is_none_or(|max| key.as_slice() <= max)).any(|key| bloom.is_none_or(|bloom| bloom.check(key.as_slice())))
    };
    let (builder, selected) = stream::iter(candidates)
        .map(Ok::<_, ParquetError>)
        .try_fold((builder, Vec::new()), async |(mut reader, mut selected), (group, leaf)| {
            let row_group = metadata.row_groups().get(group).ok_or(ParquetError::IndexOutOfBound(group, metadata.num_row_groups()))?;
            let bounds = match row_group.column(leaf).statistics() {
                Some(stats @ Statistics::FixedLenByteArray(_)) if ordered && !stats.is_min_max_deprecated() => [stats.min_bytes_opt(), stats.max_bytes_opt()],
                _ => [None, None],
            };
            let possible = contains(bounds, None);
            let bloom = OptionFuture::from(prunable.filter(|_| possible).map(|column| reader.get_row_group_column_bloom_filter(group, column))).await.transpose()?.flatten();
            let kept = possible && bloom.as_ref().is_none_or(|bloom| contains(bounds, Some(bloom)));
            let index = pages.filter(|_| kept).and_then(|pages| pages.column_index(group, leaf).zip(pages.offset_index(group, leaf)));
            match index {
                Some((ColumnIndexMetaData::FIXED_LEN_BYTE_ARRAY(page_stats), offsets)) if page_stats.num_pages() == offsets.page_locations().len() as u64 => {
                    let ends = offsets.page_locations().iter().map(|page| page.first_row_index).chain(iter::once(row_group.num_rows()));
                    ends.tuple_windows().enumerate().try_for_each(|(page, (start, end))| {
                        let row_count = usize::try_from(end - start)?;
                        let skip = page_stats.is_null_page(page) || !contains([page_stats.min_value(page), page_stats.max_value(page)], bloom.as_ref());
                        selected.push(RowSelector { row_count, skip });
                        Ok::<_, ParquetError>(())
                    })?;
                }
                _ => selected.push(RowSelector { row_count: usize::try_from(row_group.num_rows())?, skip: !kept }),
            }
            Ok((reader, selected))
        })
        .await?;
    let selection = RowSelection::from(selected);
    let selection = match scan.selection {
        Some(caller) => caller.intersection(&selection),
        None => selection,
    };
    let predicate = ArrowPredicateFn::new(ProjectionMask::leaves(descriptor, key_leaf), move |batch: RecordBatch| {
        let column = cast(batch.column(0), &target)?;
        Ok(BooleanArray::from_unary(column.as_fixed_size_binary(), |key| keys.binary_search_by(|wanted| wanted.as_slice().cmp(key)).is_ok()))
    });
    let mut predicates = scan.filter.map_or_default(RowFilter::into_predicates);
    predicates.insert(0, Box::new(predicate));
    read_schema(builder.with_row_groups(groups).with_row_selection(selection).with_row_filter(RowFilter::new(predicates)), schema)
}
