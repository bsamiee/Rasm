use core::borrow::Borrow;
use core::iter;
use core::ops::Bound;
use std::collections::{BTreeSet, HashSet};

use arrow::array::{AsArray as _, BooleanArray};
use arrow::compute::cast_with_options;
use arrow::datatypes::{Schema, SchemaRef};
use arrow_array::RecordBatch;
use arrow_schema::extension::Uuid;
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use futures_core::{Stream, TryStream};
use itertools::Itertools as _;
use newtype_uuid::{TypedUuid, TypedUuidKind};
use parquet::arrow::arrow_reader::{ArrowPredicate, ArrowPredicateFn, RowFilter, RowSelection, RowSelector};
use parquet::arrow::async_reader::AsyncFileReader;
use parquet::arrow::async_writer::AsyncFileWriter;
use parquet::arrow::{ArrowSchemaConverter, AsyncArrowWriter, ParquetRecordBatchStreamBuilder, ProjectionMask, parquet_column};
use parquet::basic::{LogicalType, SortOrder};
use parquet::bloom_filter::Sbbf;
use parquet::errors::ParquetError;
use parquet::file::metadata::ParquetMetaData;
use parquet::file::page_index::column_index::ColumnIndexMetaData;
use parquet::file::properties::{DEFAULT_COERCE_TYPES, WriterProperties};
use parquet::file::statistics::Statistics;
use serde_arrow::ArrayBuilder;
use serde_core::Serialize;
use serde_core::de::DeserializeOwned;

use crate::records::{STRICT, rows};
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
    let seed = (
        AsyncArrowWriter::try_new(async_writer, schema.clone(), Some(properties(&schema, settings)?)).map_err(RecordError::from)?,
        ArrayBuilder::from_arrow(schema.fields()).map_err(RecordError::from)?,
    );
    let (writer, _) = rows
        .try_fold(seed, async |(mut writer, mut arrays), chunk| {
            let chunk: &[T] = chunk.borrow();
            arrays.reserve(chunk.len());
            arrays.extend(chunk).map_err(RecordError::from)?;
            writer.write(&arrays.to_record_batch().map_err(RecordError::from)?).await.map_err(RecordError::from)?;
            Ok((writer, arrays))
        })
        .await?;
    writer.close().await.map_err(|source| E::from(RecordError::from(source)))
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
    let physical = builder.parquet_schema().root_schema().get_fields().len();
    let positions = |available: &Schema, target: &Schema| target.fields().iter().map(|field| available.fields().find(field.name()).map(|(index, _)| index)).collect::<Vec<_>>();
    let original = positions(source, &schema);
    rows::<T>(&schema, &RecordBatch::new_empty(source.clone()), |index, _| original[index])?;
    let mask = ProjectionMask::roots(builder.parquet_schema(), original.into_iter().flatten().filter(|&index| index < physical));
    let mut projected = None;
    Ok(builder.with_projection(mask).build()?.map(move |batch| {
        let batch = batch?;
        let projected = projected.get_or_insert_with(|| positions(batch.schema_ref(), &schema));
        rows(&schema, &batch, |index, _| projected[index])
    }))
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
    let metadata = builder.metadata().clone();
    let descriptor = metadata.file_metadata().schema_descr();
    let key_leaf = parquet_column(descriptor, builder.schema(), name).map(|(leaf, _)| leaf);
    let ordered = key_leaf.is_some_and(|leaf| metadata.file_metadata().column_order(leaf).sort_order() == SortOrder::UNSIGNED);
    let pages = metadata.page_index().filter(|_| ordered);
    let groups = key_leaf.map_or_else(Vec::new, |_| scan.row_groups.unwrap_or_else(|| (0..metadata.num_row_groups()).collect()));
    let candidates = key_leaf.into_iter().flat_map(|leaf| groups.iter().map(move |&group| (group, leaf)));
    let keys = keys.into_iter().map(|key| *key.borrow().as_bytes()).collect::<BTreeSet<_>>();
    let contains = |bounds: [Option<&[u8]>; 2], bloom: Option<&Sbbf>| {
        let [min, max] = bounds.map(|bound| bound.filter(|bytes| bytes.len() == size_of::<uuid::Bytes>()));
        keys.range::<[u8], _>((min.map_or(Bound::Unbounded, Bound::Included), Bound::Unbounded))
            .take_while(|key| max.is_none_or(|max| key.as_slice() <= max))
            .any(|key| bloom.is_none_or(|bloom| bloom.check(key.as_slice())))
    };
    let (builder, selected) = stream::iter(candidates)
        .map(Ok::<_, RecordError>)
        .try_fold((builder, Vec::new()), async |(mut reader, mut selected), (group, leaf)| {
            let row_group = metadata.row_groups().get(group).ok_or(ParquetError::IndexOutOfBound(group, metadata.num_row_groups()))?;
            let bounds = match row_group.column(leaf).statistics() {
                Some(stats @ Statistics::FixedLenByteArray(_)) if ordered && !stats.is_min_max_deprecated() => [stats.min_bytes_opt(), stats.max_bytes_opt()],
                _ => [None, None],
            };
            let possible = contains(bounds, None);
            let bloom = OptionFuture::from(possible.then(|| reader.get_row_group_column_bloom_filter(group, leaf))).await.transpose()?.flatten();
            let kept = possible && bloom.as_ref().is_none_or(|bloom| contains(bounds, Some(bloom)));
            let index = pages.filter(|_| kept).and_then(|pages| pages.column_index(group, leaf).zip(pages.offset_index(group, leaf)));
            match index {
                Some((ColumnIndexMetaData::FIXED_LEN_BYTE_ARRAY(page_stats), offsets)) if page_stats.num_pages() == offsets.page_locations().len() as u64 => {
                    let ends = offsets.page_locations().iter().map(|page| page.first_row_index).chain(iter::once(row_group.num_rows()));
                    ends.tuple_windows().enumerate().try_for_each(|(page, (start, end))| {
                        let row_count = usize::try_from(end - start).map_err(ParquetError::from)?;
                        let skip = page_stats.is_null_page(page) || !contains([page_stats.min_value(page), page_stats.max_value(page)], bloom.as_ref());
                        selected.push(RowSelector { row_count, skip });
                        Ok::<_, ParquetError>(())
                    })?;
                }
                _ => selected.push(RowSelector { row_count: usize::try_from(row_group.num_rows()).map_err(ParquetError::from)?, skip: !kept }),
            }
            Ok((reader, selected))
        })
        .await?;
    let selection = RowSelection::from(selected);
    let keys = keys.into_iter().collect::<HashSet<_>>();
    let target = field.data_type().clone();
    let predicate = ArrowPredicateFn::new(ProjectionMask::leaves(descriptor, key_leaf), move |batch: RecordBatch| {
        let column = batch.column(0);
        let cast = (column.data_type() != &target).then(|| cast_with_options(column, &target, &STRICT)).transpose()?;
        Ok(BooleanArray::from_unary(cast.as_ref().unwrap_or(column).as_fixed_size_binary(), |key| keys.contains(key)))
    });
    read_schema(
        builder
            .with_row_groups(groups)
            .with_row_selection(scan.selection.map(|caller| caller.intersection(&selection)).unwrap_or(selection))
            .with_row_filter(RowFilter::new(iter::once::<Box<dyn ArrowPredicate>>(Box::new(predicate)).chain(scan.filter.into_iter().flat_map(RowFilter::into_predicates)).collect())),
        schema,
    )
}
