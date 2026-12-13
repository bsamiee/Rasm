use core::borrow::Borrow;
use core::iter;
use core::ops::Bound;
use std::collections::{BTreeSet, HashSet};
use std::sync::Arc;

use arrow::array::{AsArray as _, BooleanArray};
use arrow::compute::cast_with_options;
use arrow::datatypes::Schema;
use arrow_array::RecordBatch;
use arrow_schema::extension::Uuid;
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use futures_core::{Stream, TryStream};
use itertools::process_results;
use newtype_uuid::{TypedUuid, TypedUuidKind};
use parquet::arrow::arrow_reader::statistics::StatisticsConverter;
use parquet::arrow::arrow_reader::{ArrowPredicate, ArrowPredicateFn, RowFilter, RowSelection, RowSelector};
use parquet::arrow::async_reader::AsyncFileReader;
use parquet::arrow::async_writer::AsyncFileWriter;
use parquet::arrow::{ArrowSchemaConverter, AsyncArrowWriter, ParquetRecordBatchStreamBuilder, ProjectionMask, parquet_column};
use parquet::basic::{LogicalType, SortOrder};
use parquet::bloom_filter::Sbbf;
use parquet::errors::ParquetError;
use parquet::file::metadata::ParquetMetaData;
use parquet::file::properties::{DEFAULT_COERCE_TYPES, WriterProperties};
use serde_arrow::ArrayBuilder;
use serde_core::Serialize;
use serde_core::de::DeserializeOwned;

use crate::{Record, STRICT, TablesError, rows};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Default)]
pub struct Scan {
    pub row_groups: Option<Vec<usize>> = None,
    pub selection: Option<RowSelection> = None,
    pub filter: Option<RowFilter> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WRITES]

pub fn properties(schema: &Schema, settings: Option<&WriterProperties>) -> Result<WriterProperties, TablesError> {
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
    E: From<TablesError>,
{
    let schema = T::schema();
    let (writer, _) = rows
        .try_fold((AsyncArrowWriter::try_new(async_writer, Arc::clone(&schema), Some(properties(&schema, settings)?)).map_err(TablesError::from)?, None), async |(mut writer, mut arrays), chunk| {
            let written = try bikeshed Result<_, TablesError> {
                let builder = arrays.get_or_try_insert_with(|| ArrayBuilder::from_arrow(schema.fields()))?;
                builder.extend(<S::Ok as Borrow<[T]>>::borrow(&chunk))?;
                writer.write(&builder.to_record_batch()?).await?
            };
            written.map(|()| (writer, arrays)).map_err(E::from)
        })
        .await?;
    writer.close().await.map_err(|source| E::from(TablesError::from(source)))
}

// --- [READS]

pub fn read<T, R>(builder: ParquetRecordBatchStreamBuilder<R>) -> Result<impl Stream<Item = Result<Vec<T>, TablesError>>, TablesError>
where
    T: Record + DeserializeOwned,
    R: AsyncFileReader + Unpin + 'static,
{
    let schema = T::schema();
    rows::<T>(&schema, &RecordBatch::new_empty(Arc::clone(builder.schema())))?;
    let mask = ProjectionMask::roots(builder.parquet_schema(), schema.fields().iter().filter_map(|field| builder.schema().column_with_name(field.name()).map(|(position, _)| position)));
    Ok(builder.with_projection(mask).build()?.map(move |batch| rows(&schema, &batch?)))
}

pub async fn lookup<T, R, K, I>(builder: ParquetRecordBatchStreamBuilder<R>, scan: Scan, column: &str, keys: I) -> Result<impl Stream<Item = Result<Vec<T>, TablesError>>, TablesError>
where
    T: Record + DeserializeOwned,
    R: AsyncFileReader + Unpin + 'static,
    K: TypedUuidKind,
    I: IntoIterator<Item: Borrow<TypedUuid<K>>>,
{
    let schema = T::schema();
    let field = schema.fields().find(column).map(|(_, field)| field).filter(|field| field.try_extension_type::<Uuid>().is_ok()).ok_or_else(|| TablesError::KeyColumn { column: column.to_owned() })?;
    match parquet_column(builder.parquet_schema(), builder.schema(), column) {
        None => read(builder.with_row_groups(Vec::new())),
        Some((leaf, _)) => {
            let metadata = Arc::clone(builder.metadata());
            let groups = scan.row_groups.unwrap_or_else(|| (0..metadata.num_row_groups()).collect());
            let row_groups = groups.iter().map(|group| metadata.row_groups().get(*group).ok_or(ParquetError::IndexOutOfBound(*group, metadata.num_row_groups()))).try_collect::<Vec<_>>()?;
            let keys = keys.into_iter().map(|key| *key.borrow().as_bytes()).collect::<BTreeSet<_>>();
            let statistics = StatisticsConverter::from_column_index(leaf, field, metadata.file_metadata().schema_descr())?;
            let ordered = metadata.file_metadata().column_order(leaf).sort_order() == SortOrder::UNSIGNED;
            let held = |min: Option<&[u8]>, max: Option<&[u8]>, bloom: Option<&Sbbf>| {
                let [min, max] = [min, max].map(|bound| bound.filter(|_| ordered));
                keys.range::<[u8], _>((min.map_or(Bound::Unbounded, Bound::Included), Bound::Unbounded))
                    .take_while(|key| max.is_none_or(|max| key.as_slice() <= max))
                    .any(|key| bloom.is_none_or(|bloom| bloom.check(key.as_slice())))
            };
            let [mins, maxes] = [StatisticsConverter::row_group_mins, StatisticsConverter::row_group_maxes].try_map(|bounds| bounds(&statistics, row_groups.iter().copied()))?;
            let pages = metadata.page_index().map(Arc::as_ref);
            let (builder, selectors) = stream::iter(iter::zip(iter::zip(&groups, &row_groups), iter::zip(mins.as_fixed_size_binary(), maxes.as_fixed_size_binary())))
                .map(Ok::<_, TablesError>)
                .try_fold((builder, Vec::new()), async |(mut reader, mut selectors), ((group, row_group), (min, max))| {
                    let rows = usize::try_from(row_group.num_rows()).map_err(ParquetError::from)?;
                    let bloom = OptionFuture::from(held(min, max, None).then(|| reader.get_row_group_column_bloom_filter(*group, leaf))).await.transpose()?;
                    match (bloom.filter(|bloom| held(min, max, bloom.as_ref())), pages) {
                        (Some(bloom), Some(pages))
                            if pages.offset_index(*group, leaf).is_some()
                                && let Some(counts) = statistics.data_page_row_counts(pages, metadata.row_groups(), iter::once(group))? =>
                        {
                            let [page_mins, page_maxes] =
                                [StatisticsConverter::data_page_mins, StatisticsConverter::data_page_maxes].try_map(|bounds| bounds(&statistics, pages, iter::once(group)))?;
                            process_results(
                                iter::zip(iter::zip(page_mins.as_fixed_size_binary(), page_maxes.as_fixed_size_binary()), counts.values())
                                    .map(|((page_min, page_max), count)| usize::try_from(*count).map(|row_count| RowSelector { row_count, skip: !held(page_min, page_max, bloom.as_ref()) })),
                                |spans| selectors.extend(spans),
                            )
                            .map_err(ParquetError::from)?;
                        }
                        (bloom, _) => selectors.push(RowSelector { row_count: rows, skip: bloom.is_none() }),
                    }
                    Ok((reader, selectors))
                })
                .await?;
            let selection = RowSelection::from(selectors);
            let keys = keys.into_iter().collect::<HashSet<_>>();
            let target = field.data_type().clone();
            let predicate = ArrowPredicateFn::new(ProjectionMask::leaves(metadata.file_metadata().schema_descr(), [leaf]), move |batch: RecordBatch| {
                Ok(cast_with_options(batch.column(0), &target, &STRICT)?.as_fixed_size_binary().iter().map(|key| key.map(|key| keys.contains(key))).collect::<BooleanArray>())
            });
            read(
                builder
                    .with_row_groups(groups)
                    .with_row_selection(scan.selection.map(|caller| caller.intersection(&selection)).unwrap_or(selection))
                    .with_row_filter(RowFilter::new(iter::once::<Box<dyn ArrowPredicate>>(Box::new(predicate)).chain(scan.filter.into_iter().flat_map(RowFilter::into_predicates)).collect())),
            )
        }
    }
}
