use core::iter;
use core::num::NonZero;
use core::ops::Range;

use typst::layout::{Abs, Dir, Fragment, Frame, Point, Rect, Regions, Rel, Size};
use typst_utils::Numeric as _;

use self::balance::Series;
use super::{enclose, occupied_bounds};

// --- [MODULES] -------------------------------------------------------------------------

mod balance;
pub(crate) mod pagination;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ALLOCATION]

#[derive(Debug, Clone, Hash)]
pub enum Group<C = Frame, B = Fragment> {
    Column(C),
    Band(B),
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

// --- [COLUMN_LAYOUT]

#[derive(Debug, Clone, Copy, Default)]
pub struct Columns {
    pub count: NonZero<u32> = NonZero::<u32>::MIN,
    pub minimum: Rel<Abs>,
    pub gutter: Abs,
    pub gap: Abs,
    pub height: Option<Rel<Abs>>,
    pub direction: Dir = Dir::LTR,
}

impl Columns {
    #[must_use]
    pub fn allocate(self, mut regions: Regions<'_>, groups: &[Group], cost: impl Fn(&Allocation) -> f64) -> Plan {
        let groups: Vec<Group> = groups
            .iter()
            .map(|group| match group {
                Group::Column(frame) => Group::Column(occupied(frame.clone())),
                Group::Band(fragment) => Group::Band(occupied_fragment(fragment.clone())),
            })
            .collect();
        let width = groups
            .iter()
            .filter_map(|group| match group {
                Group::Column(frame) => Some(frame.width()),
                Group::Band(_) => None,
            })
            .max()
            .unwrap_or_default();
        let columns = self.fit(regions.size.x, groups.len(), width);
        regions.size.x = match regions.size.x {
            available if available.is_finite() => available,
            _ => groups
                .iter()
                .filter_map(|group| match group {
                    Group::Column(_) => None,
                    Group::Band(fragment) => fragment.iter().map(Frame::width).max(),
                })
                .fold(columns.span(width.max(columns.minimum.abs)), Abs::max),
        };
        columns.place(regions, &groups, &cost)
    }

    fn fit(self, width: Abs, groups: usize, measured: Abs) -> Self {
        let gutter = self.gutter.max(Abs::zero());
        let minimum = self.minimum.relative_to(width).max(measured);
        let maximum = self.count.get().min(groups.saturating_cast::<u32>());
        let count = (1..=maximum).rev().find(|&count| width.fits((minimum + gutter) * f64::from(count) - gutter)).and_then(NonZero::new).unwrap_or(NonZero::<u32>::MIN);
        Self { count, gutter, gap: self.gap.max(Abs::zero()), ..self }
    }

    fn span(self, width: Abs) -> Abs { (width + self.gutter) * f64::from(self.count.get()) - self.gutter }

    fn width(self, span: Abs) -> Abs { ((span + self.gutter) / f64::from(self.count.get()) - self.gutter).max(Abs::zero()) }

    fn place(self, regions: Regions<'_>, groups: &[Group], cost: &impl Fn(&Allocation) -> f64) -> Plan {
        let mut cursor = Cursor { page: 0, top: Abs::zero(), regions };
        let mut allocations = Vec::new();
        let blank = || Frame::soft(Size::new(regions.size.x, Abs::zero()));
        let mut pages = vec![blank()];
        let mut place = |index: usize, origin: Point, frame: &Frame| {
            pages.resize_with(index + 1, blank);
            let page = &mut pages[index];
            page.size_mut().y.set_max(origin.y + frame.height());
            page.size_mut().x.set_max(origin.x + frame.width());
            _ = (!page.has_baseline() && frame.has_baseline()).then(|| page.set_baseline(origin.y + frame.baseline()));
            page.push_frame(origin, frame.clone());
        };
        groups
            .chunk_by(|left, right| matches!((left, right), (Group::Column(_), Group::Column(_))))
            .scan(0, |index, run| {
                let offset = *index;
                *index += run.len();
                Some((offset, run))
            })
            .for_each(|(offset, run)| match run {
                [Group::Band(fragment)] => fragment.iter().enumerate().for_each(|(index, frame)| {
                    let allocation = cursor.band(offset, index, frame.size(), self.gap);
                    place(allocation.page, allocation.bounds.min, frame);
                    allocations.push(allocation);
                }),
                _ => {
                    let series = Series::new(run, offset, self.gap);
                    let chosen = series.split(self, &mut cursor, cost);
                    let bottom = chosen.iter().rev().take_while(|entry| entry.page == cursor.page && entry.bounds.min.y == cursor.top).map(|entry| entry.bounds.max.y).max().unwrap_or(cursor.top);
                    cursor.top = bottom + self.gap;
                    chosen.iter().flat_map(|entry| series.positions(entry)).for_each(|(page, origin, frame)| place(page, origin, frame));
                    allocations.extend(chosen);
                }
            });
        Plan { allocations, fragment: Fragment::frames(pages) }
    }
}

// --- [REGION_TRAVERSAL]

#[derive(Clone, Copy)]
struct Cursor<'regions> {
    page: usize,
    top: Abs,
    regions: Regions<'regions>,
}

impl Cursor<'_> {
    fn advance(mut self) -> Self {
        self.regions.next();
        Self { page: self.page + 1, top: Abs::zero(), ..self }
    }

    fn fit(&mut self, height: Abs) {
        *self = iter::successors(Some(*self), |current| {
            let needs_space = !(current.regions.size.y - current.top).fits(height);
            let can_advance = current.regions.may_progress() || (current.top > Abs::zero() && current.regions.may_break());
            (needs_space && can_advance).then(|| current.advance())
        })
        .last()
        .unwrap_or(*self);
    }

    fn band(&mut self, group: usize, index: usize, size: Size, gap: Abs) -> Allocation {
        _ = (index > 0 && self.regions.may_break()).then(|| *self = self.advance());
        self.fit(size.y);
        let origin = Point::new(Abs::zero(), self.top);
        self.top += size.y + gap;
        Allocation { groups: group..group + 1, page: self.page, column: None, bounds: Rect::from_pos_size(origin, Size::new(self.regions.size.x.max(size.x), size.y)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn occupied(frame: Frame) -> Frame {
    let bounds = occupied_bounds(&frame);
    enclose(frame, bounds)
}

fn occupied_fragment(fragment: Fragment) -> Fragment { Fragment::frames(fragment.into_iter().map(occupied).collect()) }
