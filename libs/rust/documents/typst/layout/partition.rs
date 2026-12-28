use core::cmp::Reverse;
use core::iter;
use core::num::NonZeroU32;
use core::ops::Range;

use typst::layout::{Abs, Dir, Fragment, Frame, Point, Rect, Regions, Rel, Size};
use typst_utils::{Numeric as _, Scalar};

use super::{enclose, occupied_bounds};

mod native;

pub(crate) use native::PaginateElem;

#[derive(Debug, Clone, Copy, Default)]
pub struct Columns {
    pub count: NonZeroU32 = NonZeroU32::MIN,
    pub minimum: Rel<Abs>,
    pub gutter: Abs,
    pub gap: Abs,
    pub height: Option<Rel<Abs>>,
    pub direction: Dir = Dir::LTR,
}

#[derive(Debug, Clone)]
pub enum Group {
    Column(Frame),
    Band(Fragment),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Allocation {
    pub groups: Range<usize>,
    pub page: usize,
    pub column: Option<u32>,
    pub bounds: Rect,
}

#[derive(Debug, Clone)]
pub struct Plan {
    pub allocations: Vec<Allocation>,
    pub fragment: Fragment,
}

impl Columns {
    #[must_use]
    pub fn allocate(self, mut regions: Regions<'_>, groups: &[Group], cost: impl Fn(&Allocation) -> f64) -> Plan {
        let groups = groups.iter().map(|group| match group {
            Group::Column(frame) => Group::Column(occupied(frame.clone())),
            Group::Band(fragment) => Group::Band(occupied_fragment(fragment.clone())),
        }).collect::<Vec<_>>();
        let width = groups.iter().filter_map(|group| match group {
            Group::Column(frame) => Some(frame.width()),
            Group::Band(_) => None,
        }).max().unwrap_or_default();
        let columns = self.fit(regions.size.x, groups.len(), width);
        regions.size.x = match regions.size.x {
            width if width.is_finite() => width,
            _ => groups.iter().filter_map(|group| match group {
                Group::Column(_) => None,
                Group::Band(fragment) => fragment.iter().map(Frame::width).max(),
            }).fold(columns.span(width.max(columns.minimum.abs)), Abs::max),
        };
        columns.place(regions, &groups, &cost)
    }

    fn fit(self, width: Abs, groups: usize, measured: Abs) -> Self {
        let gutter = self.gutter.max(Abs::zero());
        let minimum = self.minimum.relative_to(width).max(measured);
        let maximum = self.count.get().min(groups.try_into().unwrap_or(u32::MAX));
        let count = (1..=maximum).rev().find(|&count| width.fits((minimum + gutter) * f64::from(count) - gutter))
            .and_then(NonZeroU32::new).unwrap_or(NonZeroU32::MIN);
        Self { count, gap: self.gap.max(Abs::zero()), gutter, ..self }
    }

    fn span(self, width: Abs) -> Abs { (width + self.gutter) * f64::from(self.count.get()) - self.gutter }

    fn width(self, span: Abs) -> Abs { ((span + self.gutter) / f64::from(self.count.get()) - self.gutter).max(Abs::zero()) }

    fn place(self, regions: Regions<'_>, groups: &[Group], cost: &impl Fn(&Allocation) -> f64) -> Plan {
        let mut cursor = Cursor { page: 0, top: Abs::zero(), regions };
        let mut allocations = Vec::new();
        let page = || Frame::soft(Size::new(regions.size.x, Abs::zero()));
        let mut pages = vec![page()];
        let mut place = |index: usize, origin: Point, frame: &Frame| {
            pages.resize_with(index + 1, page);
            let page = &mut pages[index];
            page.size_mut().y.set_max(origin.y + frame.height());
            page.size_mut().x.set_max(origin.x + frame.width());
            _ = (!page.has_baseline() && frame.has_baseline()).then(|| page.set_baseline(origin.y + frame.baseline()));
            page.push_frame(origin, frame.clone());
        };
        groups.chunk_by(|left, right| matches!((left, right), (Group::Column(_), Group::Column(_))))
            .scan(0, |index, run| {
                let offset = *index;
                *index += run.len();
                Some((offset, run))
            }).for_each(|(offset, run)| match run {
                [Group::Band(fragment)] => fragment.iter().enumerate().for_each(|(index, frame)| {
                    _ = (index > 0 && cursor.regions.may_break()).then(|| cursor.advance());
                    cursor.fit(frame.height());
                    let origin = Point::new(Abs::zero(), cursor.top);
                    allocations.push(Allocation {
                        groups: offset..offset + 1, page: cursor.page, column: None,
                        bounds: Rect::from_pos_size(origin, Size::new(regions.size.x.max(frame.width()), frame.height())),
                    });
                    cursor.top += frame.height() + self.gap;
                    place(cursor.page, origin, frame);
                }),
                _ => {
                    let columns = run.iter().filter_map(|group| match group {
                        Group::Column(frame) => Some(frame),
                        Group::Band(_) => None,
                    }).collect::<Vec<_>>();
                    let series = Series::new(&columns, self.gap);
                    let chosen = self.split(&series, &mut cursor, offset, cost);
                    let bottom = chosen.iter().rev()
                        .take_while(|entry| entry.page == cursor.page && entry.bounds.min.y == cursor.top)
                        .map(|entry| entry.bounds.max.y)
                        .max().unwrap_or(cursor.top);
                    cursor.top = bottom + self.gap;
                    chosen.iter().for_each(|entry| {
                        let origin = entry.bounds.min;
                        let start = entry.groups.start - offset;
                        (start..entry.groups.end - offset).for_each(|index| {
                            let y = origin.y + (series.offsets[index] - series.offsets[start]);
                            place(entry.page, Point::new(origin.x, y), columns[index]);
                        });
                    });
                    allocations.extend(chosen);
                }
            });
        Plan { allocations, fragment: Fragment::frames(pages) }
    }

    fn split(self, series: &Series, cursor: &mut Cursor<'_>, offset: usize, cost: &impl Fn(&Allocation) -> f64) -> Vec<Allocation> {
        let width = self.width(cursor.regions.size.x).max(series.width);
        let row = |start, end, page, top, limit| {
            let mut previous = start;
            (0..self.count.get()).map_while(move |column| {
                let end = series.furthest(previous, limit).min(end);
                (end > previous).then(|| {
                    previous = end;
                    let physical = match self.direction.is_positive() {
                        true => column,
                        false => self.count.get() - 1 - column,
                    };
                    let x = (width + self.gutter) * f64::from(physical);
                    Slot { page, column, origin: Point::new(x, top), width, limit, end }
                })
            })
        };

        let length = series.offsets.len() - 1;
        let mut slots = Vec::new();
        let mut start = 0;
        while start < length {
            let first = series.extent(start, start + 1);
            cursor.fit(first);
            let full = match cursor.regions.full {
                value if value.is_finite() => value,
                _ => series.extent(0, length),
            };
            let available = cursor.regions.size.y - cursor.top;
            let limit = self.height.map_or(available, |height| height.relative_to(full).min(available)).max(first);
            slots.extend(row(start, length, cursor.page, cursor.top, limit));
            start = slots.last().map_or(length, |slot| slot.end);
            _ = (start < length).then(|| cursor.top += limit + self.gap);
        }
        let balance = |start, end, page, top| {
            let limit = series.balance(start, end, self.count.get());
            let balanced = row(start, end, page, top, limit).collect::<Vec<_>>();
            series.solve(&balanced, start, offset, cost)
        };
        match self.height {
            Some(_) => series.solve(&slots, 0, offset, cost),
            None if slots[0].page == cursor.page && slots[0].origin.y == cursor.top => balance(0, length, cursor.page, cursor.top),
            None => series.solve(&slots, 0, offset, cost)
                .chunk_by(|left, right| left.page == right.page && left.bounds.min.y == right.bounds.min.y)
                .flat_map(|band| {
                    let first = &band[0];
                    balance(first.groups.start - offset, band[band.len() - 1].groups.end - offset, first.page, first.bounds.min.y)
                }).collect(),
        }
    }
}

fn occupied(frame: Frame) -> Frame {
    let bounds = occupied_bounds(&frame);
    enclose(frame, bounds)
}

fn occupied_fragment(fragment: Fragment) -> Fragment {
    Fragment::frames(fragment.into_iter().map(occupied).collect())
}

struct Cursor<'regions> {
    page: usize,
    top: Abs,
    regions: Regions<'regions>,
}

impl Cursor<'_> {
    fn advance(&mut self) {
        self.page += 1;
        self.top = Abs::zero();
        self.regions.next();
    }

    fn fit(&mut self, height: Abs) {
        while !(self.regions.size.y - self.top).fits(height)
            && (self.regions.may_progress() || (self.top > Abs::zero() && self.regions.may_break())) {
            self.advance();
        }
    }
}

#[derive(Clone, Copy)]
struct Slot {
    page: usize,
    column: u32,
    origin: Point,
    width: Abs,
    limit: Abs,
    end: usize,
}

struct Series {
    width: Abs,
    offsets: Vec<Abs>,
    gap: Abs,
}

impl Series {
    fn new(frames: &[&Frame], gap: Abs) -> Self {
        let offsets = iter::once(Abs::zero()).chain(frames.iter().scan(Abs::zero(), |sum, frame| {
            *sum += frame.height() + gap;
            Some(*sum)
        })).collect();
        Self { width: frames.iter().map(|frame| frame.width()).max().unwrap_or_default(), offsets, gap }
    }

    fn extent(&self, start: usize, end: usize) -> Abs {
        (self.offsets[end] - self.offsets[start] - self.gap).max(Abs::zero())
    }

    fn furthest(&self, start: usize, limit: Abs) -> usize {
        start + self.offsets[start + 1..].partition_point(|offset| limit.fits(*offset - self.offsets[start] - self.gap))
    }

    fn balance(&self, first: usize, end: usize, count: u32) -> Abs {
        let entries = first..=end;
        match count.strict_cast::<usize>() {
            columns if columns < end - first => {
                let initial = entries.clone().map(|index| self.extent(first, index)).collect::<Vec<_>>();
                (1..columns).fold(initial, |previous, _| {
                    let mut cut = first;
                    entries.clone().map(|index| {
                        while cut < index && previous[cut - first] < self.extent(cut, index) {
                            cut += 1;
                        }
                        let peak = |at: usize| previous[at - first].max(self.extent(at, index));
                        peak(cut).min(peak(cut.saturating_sub(1).max(first)))
                    }).collect()
                })[end - first]
            }
            _ => (first..end).map(|index| self.extent(index, index + 1)).max().unwrap_or_default(),
        }
    }

    fn solve(&self, slots: &[Slot], begin: usize, offset: usize, cost: &impl Fn(&Allocation) -> f64) -> Vec<Allocation> {
        let end = slots.last().map_or(begin, |slot| slot.end);
        let mut next = end;
        let mut suffix = vec![Some(Scalar::ZERO)];
        let mut choices = Vec::with_capacity(slots.len());
        slots.iter().enumerate().rev().for_each(|(index, slot)| {
            let first = self.offsets[..next].partition_point(|start| !slot.limit.fits(self.offsets[next] - *start - self.gap)).max(begin);
            let last = index.checked_sub(1).map_or(begin, |prev| slots[prev].end);
            let (prices, ends) = (first..=last).map(|start| {
                (next.max(start + 1)..=slot.end)
                    .take_while(|&stop| slot.limit.fits(self.extent(start, stop)))
                    .filter_map(|stop| {
                        let tail = suffix[stop - next]?;
                        let height = self.extent(start, stop);
                        let allocation = slot.allocation(offset, start, stop, height);
                        let slack = Scalar::new(1.0 - height / slot.limit);
                        Some((tail + Scalar::new(cost(&allocation)) + slack.powi(2), Reverse(stop)))
                    })
                    .min()
                    .map_or((None, start), |(cost, Reverse(stop))| (Some(cost), stop))
            }).unzip::<_, _, Vec<_>, Vec<_>>();
            choices.push((first, ends));
            suffix = prices;
            next = first;
        });
        slots.iter().zip(choices.into_iter().rev()).scan(begin, |start, (slot, (first, ends))| {
            let stop = ends[*start - first];
            let allocation = slot.allocation(offset, *start, stop, self.extent(*start, stop));
            *start = stop;
            Some(allocation)
        }).collect()
    }
}

impl Slot {
    fn allocation(self, offset: usize, start: usize, end: usize, height: Abs) -> Allocation {
        Allocation {
            groups: offset + start..offset + end,
            page: self.page,
            column: Some(self.column),
            bounds: Rect::from_pos_size(self.origin, Size::new(self.width, height)),
        }
    }
}
