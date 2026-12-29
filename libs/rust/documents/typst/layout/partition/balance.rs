use core::cmp::Reverse;
use core::iter;
use core::ops::Range;

use typst::layout::{Abs, Dir, Frame, Point, Rect, Size};
use typst_utils::{Numeric as _, Scalar};

use super::{Allocation, Columns, Cursor, Group};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Slot {
    page: usize,
    column: u32,
    origin: Point,
    width: Abs,
    limit: Abs,
    end: usize,
}

impl Slot {
    fn allocation(self, groups: Range<usize>, height: Abs) -> Allocation {
        Allocation { groups, page: self.page, column: Some(self.column), bounds: Rect::from_pos_size(self.origin, Size::new(self.width, height)) }
    }
}

pub(super) struct Series<'group> {
    frames: Vec<&'group Frame>,
    offsets: Vec<Abs>,
    start: usize,
    gap: Abs,
}

impl<'group> Series<'group> {
    pub(super) fn new(groups: &'group [Group], start: usize, gap: Abs) -> Self {
        let frames = groups
            .iter()
            .filter_map(|group| match group {
                Group::Column(frame) => Some(frame),
                Group::Band(_) => None,
            })
            .collect::<Vec<_>>();
        let offsets = iter::once(Abs::zero())
            .chain(frames.iter().scan(Abs::zero(), |sum, frame| {
                *sum += frame.height() + gap;
                Some(*sum)
            }))
            .collect();
        Self { frames, offsets, start, gap }
    }

    // --- [PLACEMENT]

    pub(super) fn positions(&self, entry: &Allocation) -> impl Iterator<Item = (usize, Point, &'group Frame)> {
        let start = entry.groups.start - self.start;
        let origin = entry.bounds.min;
        (start..entry.groups.end - self.start).map(move |index| {
            let y = origin.y + (self.offsets[index] - self.offsets[start]);
            (entry.page, Point::new(origin.x, y), self.frames[index])
        })
    }

    pub(super) fn split(&self, columns: Columns, cursor: &mut Cursor<'_>, cost: &impl Fn(&Allocation) -> f64) -> Vec<Allocation> {
        let width = self.frames.iter().map(|frame| frame.width()).fold(columns.width(cursor.regions.size.x), Abs::max);
        let count = columns.count.get();
        let place = |Range { start, end }: Range<usize>, column, page, top, limit: Abs| {
            let length = self.offsets[start + 1..=end].partition_point(|&offset| limit.fits(offset - self.offsets[start] - self.gap));
            let physical = match columns.direction {
                Dir::LTR | Dir::TTB => column,
                Dir::RTL | Dir::BTT => count - 1 - column,
            };
            let x = (width + columns.gutter) * f64::from(physical);
            (length > 0).then_some(Slot { page, column, origin: Point::new(x, top), width, limit, end: start + length })
        };
        let next = |slot: &Slot, end| {
            let column = slot.column + 1;
            (column < count).then_some(())?;
            place(slot.end..end, column, slot.page, slot.origin.y, slot.limit)
        };

        let length = self.frames.len();
        let top = cursor.top;
        let mut row = |start, origin| {
            let first = self.extent(start, start + 1);
            cursor.top = origin;
            cursor.fit(first);
            let full = match cursor.regions.full {
                value if value.is_finite() => value,
                _ => self.extent(0, length),
            };
            let available = cursor.regions.size.y - cursor.top;
            let limit = columns.height.map_or(available, |height| height.relative_to(full).min(available)).max(first);
            place(start..length, 0, cursor.page, cursor.top, limit)
        };
        let slots = iter::successors(row(0, top), |slot| {
            (slot.end < length).then_some(())?;
            next(slot, length).or_else(|| row(slot.end, slot.origin.y + (slot.limit + self.gap)))
        })
        .collect::<Vec<_>>();

        let balance = |start, end, page, origin| {
            let limit = self.balance(start, end, count);
            let first = place(start..end, 0, page, origin, limit);
            let balanced = iter::successors(first, |slot| next(slot, end)).collect::<Vec<_>>();
            self.solve(&balanced, start, cost)
        };
        match columns.height {
            Some(_) => self.solve(&slots, 0, cost),
            None if slots[0].page == cursor.page && slots[0].origin.y == cursor.top => balance(0, length, cursor.page, cursor.top),
            None => self
                .solve(&slots, 0, cost)
                .chunk_by(|left, right| left.page == right.page && left.bounds.min.y == right.bounds.min.y)
                .flat_map(|band| {
                    let first = &band[0];
                    balance(first.groups.start - self.start, band[band.len() - 1].groups.end - self.start, first.page, first.bounds.min.y)
                })
                .collect(),
        }
    }

    // --- [COLUMN_BREAKS]

    fn extent(&self, start: usize, end: usize) -> Abs { (self.offsets[end] - self.offsets[start] - self.gap).max(Abs::zero()) }

    fn balance(&self, first: usize, end: usize, count: u32) -> Abs {
        let entries = first..=end;
        let layer = |previous: Vec<Abs>, _| {
            entries
                .clone()
                .scan(first, |cut, index| {
                    *cut = (*cut..index).find(|&at| previous[at - first] >= self.extent(at, index)).unwrap_or(index);
                    let peak = |at: usize| previous[at - first].max(self.extent(at, index));
                    Some(peak(*cut).min(peak(cut.saturating_sub(1).max(first))))
                })
                .collect()
        };
        match count.strict_cast::<usize>() {
            columns if columns < end - first => {
                let initial = entries.clone().map(|index| self.extent(first, index)).collect();
                (1..columns).fold(initial, layer)[end - first]
            }
            _ => (first..end).map(|index| self.extent(index, index + 1)).max().unwrap_or_default(),
        }
    }

    fn solve(&self, slots: &[Slot], begin: usize, cost: &impl Fn(&Allocation) -> f64) -> Vec<Allocation> {
        let end = slots.last().map_or(begin, |slot| slot.end);
        let choices = slots
            .iter()
            .enumerate()
            .rev()
            .scan((end, vec![Some(Scalar::ZERO)]), |(next, suffix), (index, slot)| {
                let first = self.offsets[..*next].partition_point(|&start| !slot.limit.fits(self.offsets[*next] - start - self.gap)).max(begin);
                let last = index.checked_sub(1).map_or(begin, |prev| slots[prev].end);
                let (prices, ends) = (first..=last)
                    .map(|start| {
                        ((*next).max(start + 1)..=slot.end)
                            .map(|stop| (stop, self.extent(start, stop)))
                            .take_while(|&(_, height)| slot.limit.fits(height))
                            .filter_map(|(stop, height)| {
                                let tail = suffix[stop - *next]?;
                                let allocation = slot.allocation(self.start + start..self.start + stop, height);
                                let slack = Scalar::new(1.0 - height / slot.limit);
                                Some((tail + Scalar::new(cost(&allocation)) + slack.powi(2), Reverse(stop)))
                            })
                            .min()
                            .map_or((None, start), |(price, Reverse(stop))| (Some(price), stop))
                    })
                    .unzip::<_, _, Vec<_>, Vec<_>>();
                (*next, *suffix) = (first, prices);
                Some((first, ends))
            })
            .collect::<Vec<_>>();
        iter::zip(slots, choices.into_iter().rev())
            .scan(begin, |start, (slot, (first, ends))| {
                let stop = ends[*start - first];
                let allocation = slot.allocation(self.start + *start..self.start + stop, self.extent(*start, stop));
                *start = stop;
                Some(allocation)
            })
            .collect()
    }
}
