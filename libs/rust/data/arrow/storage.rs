use core::borrow::Borrow;
use core::iter;
use core::ops::Bound;
use std::collections::{BTreeSet, HashSet};
use std::sync::Arc;

use arrow::array::{AsArray, BooleanArray, UInt64Array};
use arrow::compute::cast_with_options;
use arrow::datatypes::Schema;
use arrow_array::RecordBatch;
use arrow_schema::extension::Uuid;
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use futures_core::{Stream, TryStream};
use itertools::{Itertools as _, izip};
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
    let seed = (
        AsyncArrowWriter::try_new(async_writer, schema.clone(), Some(properties(&schema, settings)?)).map_err(TablesError::from)?,
        ArrayBuilder::from_arrow(schema.fields()).map_err(TablesError::from)?,
    );
    let (writer, _) = rows
        .try_fold(seed, async |(mut writer, mut arrays), chunk| {
            arrays.extend(<S::Ok as Borrow<[T]>>::borrow(&chunk)).map_err(TablesError::from)?;
            writer.write(&arrays.to_record_batch().map_err(TablesError::from)?).await.map_err(TablesError::from)?;
            Ok((writer, arrays))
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
    rows::<T>(&schema, &RecordBatch::new_empty(builder.schema().clone()))?;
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
    let metadata = builder.metadata().clone();
    let descriptor = metadata.file_metadata().schema_descr();
    let located = parquet_column(builder.parquet_schema(), builder.schema(), column)
        .map(|(leaf, _)| {
            StatisticsConverter::from_column_index(leaf, field, descriptor).map(|statistics| (leaf, statistics, metadata.file_metadata().column_order(leaf).sort_order() == SortOrder::UNSIGNED))
        })
        .transpose()?;
    let groups = if located.is_none() { Vec::new() } else { scan.row_groups.unwrap_or_else(|| (0..metadata.num_row_groups()).collect()) };
    let row_groups = groups.iter().map(|&group| metadata.row_groups().get(group).ok_or(ParquetError::IndexOutOfBound(group, metadata.num_row_groups()))).collect::<Result<Vec<_>, _>>()?;
    let extremes = located
        .as_ref()
        .map(|(_, statistics, _)| [StatisticsConverter::row_group_mins, StatisticsConverter::row_group_maxes].try_map(|extreme| extreme(statistics, row_groups.iter().copied())))
        .transpose()?;
    let candidates = iter::zip(&located, &extremes)
        .flat_map(|((leaf, statistics, ordered), [mins, maxes])| izip!(iter::repeat((*leaf, statistics, *ordered)), &groups, &row_groups, mins.as_fixed_size_binary(), maxes.as_fixed_size_binary()))
        .collect::<Vec<_>>();
    let keys = keys.into_iter().map(|key| *key.borrow().as_bytes()).collect::<BTreeSet<_>>();
    let held = |ordered: bool, bounds: [Option<&[u8]>; 2], bloom: Option<&Sbbf>| {
        let [min, max] = bounds.map(|bound| bound.filter(|_| ordered));
        keys.range::<[u8], _>((min.map_or(Bound::Unbounded, Bound::Included), Bound::Unbounded))
            .take_while(|key| max.is_none_or(|max| key.as_slice() <= max))
            .any(|key| bloom.is_none_or(|bloom| bloom.check(key.as_slice())))
    };
    let (builder, blooms) = stream::iter(&candidates)
        .map(Ok::<_, TablesError>)
        .try_fold((builder, Vec::new()), async |(mut reader, mut blooms), &((leaf, _, ordered), &group, _, min, max)| {
            blooms.push(OptionFuture::from(held(ordered, [min, max], None).then_some(reader.get_row_group_column_bloom_filter(group, leaf))).await.transpose()?);
            Ok((reader, blooms))
        })
        .await?;
    let index = metadata.page_index().map(Arc::as_ref);
    let selection = iter::zip(&candidates, blooms)
        .map(|(&((leaf, statistics, ordered), &group, row_group, min, max), fetched)| -> Result<Vec<RowSelector>, TablesError> {
            let bloom = fetched.as_ref().and_then(Option::as_ref);
            let kept = fetched.is_some() && held(ordered, [min, max], bloom);
            let paged = index.filter(|pages| kept && pages.offset_index(group, leaf).is_some());
            let counts = paged.map(|pages| statistics.data_page_row_counts(pages, metadata.row_groups(), iter::once(&group))).transpose()?.flatten();
            let page_mins = paged.map(|pages| statistics.data_page_mins(pages, iter::once(&group))).transpose()?;
            let page_maxes = paged.map(|pages| statistics.data_page_maxes(pages, iter::once(&group))).transpose()?;
            let rows = usize::try_from(row_group.num_rows()).map_err(ParquetError::from)?;
            Ok(izip!(page_mins.iter().flat_map(AsArray::as_fixed_size_binary), page_maxes.iter().flat_map(AsArray::as_fixed_size_binary), counts.iter().flat_map(UInt64Array::values))
                .map(|(page_min, page_max, &count)| usize::try_from(count).map(|row_count| RowSelector { row_count, skip: !held(ordered, [page_min, page_max], bloom) }))
                .chain(counts.is_none().then_some(Ok(RowSelector { row_count: rows, skip: !kept })))
                .collect::<Result<Vec<_>, _>>()
                .map_err(ParquetError::from)?)
        })
        .flatten_ok()
        .collect::<Result<RowSelection, _>>()?;
    let keys = keys.into_iter().collect::<HashSet<_>>();
    let target = field.data_type().clone();
    let predicate = ArrowPredicateFn::new(ProjectionMask::leaves(descriptor, located.as_ref().map(|&(leaf, ..)| leaf)), move |batch: RecordBatch| {
        Ok(cast_with_options(batch.column(0), &target, &STRICT)?.as_fixed_size_binary().iter().map(|key| key.map(|key| keys.contains(key))).collect::<BooleanArray>())
    });
    read(
        builder
            .with_row_groups(groups)
            .with_row_selection(scan.selection.map(|caller| caller.intersection(&selection)).unwrap_or(selection))
            .with_row_filter(RowFilter::new(iter::once::<Box<dyn ArrowPredicate>>(Box::new(predicate)).chain(scan.filter.into_iter().flat_map(RowFilter::into_predicates)).collect())),
    )
}
