use core::iter;
use core::num::NonZero;

use typst::foundations::{Content, Packed, Smart};
use typst::layout::{Sizing, TrackSizings};
use typst::model::{TableCell, TableChild, TableElem, TableHeader, TableItem};
use typst::pdf::{TableCellKind, TableHeaderScope};

use super::Series;

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<T, const N: usize> Series<T, N> {
    #[must_use]
    pub fn table<const C: usize>(
        &self,
        mut row: impl FnMut(&T) -> (Content, [Content; C]),
        key: Content,
        headings: [Content; C],
    ) -> TableElem {
        let cells = |label, values: [Content; C]| iter::once(label)
            .chain(values.into_iter().map(TableCell::new))
            .map(|cell| TableItem::Cell(Packed::new(cell)));
        let header = TableHeader::new(cells(TableCell::new(key), headings).collect());
        let columns = TrackSizings(iter::repeat_n(Sizing::Auto, header.children.len()).collect());
        let rows = self.records.iter().flat_map(|(record, _)| {
            let (key, values) = row(record);
            let label = TableCell::new(key).with_kind(Smart::Custom(TableCellKind::Header(NonZero::<u32>::MIN, TableHeaderScope::Row)));
            cells(label, values).map(TableChild::Item)
        });
        TableElem::new(iter::once(TableChild::Header(Packed::new(header))).chain(rows).collect()).with_columns(columns)
    }
}
