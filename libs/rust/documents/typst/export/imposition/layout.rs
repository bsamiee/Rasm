use core::num::NonZero;

use itertools::Either;
use typst::layout::{Abs, Axes, Axis, Dir, Point, Ratio, Rect, Sides, Size, Transform};
use typst::utils::Get as _;
use typst_layout::PagedDocument;

use super::{Imposition, Layout, LayoutError, Rotation, Sheet, Slot, Stock, bounds, contains_rect, pad, positive};
use crate::layout::geometry::{intersect, union};

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Layout {
    pub fn impose<'source>(self, source: &'source PagedDocument, pages: &[Option<NonZero<usize>>], mut stock: impl FnMut(NonZero<usize>) -> Stock) -> Result<Imposition<'source>, LayoutError> {
        let sheets = match self {
            Self::Grid { dimensions, reading, gutter, duplex, cut_and_stack } => {
                let sides = usize::from(duplex.is_some()) + 1;
                let cells = dimensions
                    .x
                    .get()
                    .checked_mul(dimensions.y.get())
                    .filter(|&cells| core::alloc::Layout::array::<Slot>(cells).is_ok() && core::alloc::Layout::array::<super::Placement>(cells).is_ok())
                    .ok_or(LayoutError::Grid(dimensions))?;
                let count = pages.len().div_ceil(cells.checked_mul(sides).ok_or(LayoutError::Grid(dimensions))?);
                let run = dimensions.get(reading.axis()).get();
                let coordinates = move |cell: usize| {
                    let (step, line) = (cell % run, cell / run);
                    match reading {
                        Dir::LTR => Axes::new(step, line),
                        Dir::RTL => Axes::new(run - 1 - step, line),
                        Dir::TTB => Axes::new(line, step),
                        Dir::BTT => Axes::new(line, run - 1 - step),
                    }
                };
                let stack_height = cut_and_stack.then_some(count);
                let index = move |sheet: usize, side: usize, cell: usize| match stack_height {
                    Some(height) => (cell * height + sheet) * sides + side,
                    None => (sheet * sides + side) * cells + cell,
                };
                let placements = move |sheet, side| (0..cells).map(move |cell| (coordinates(cell), pages.get(index(sheet, side, cell)).copied().flatten()));
                Either::Left((0..count).map(move |sheet| stock(NonZero::<usize>::MIN.strict_add(sheet)).grid(dimensions, gutter, duplex, |side| placements(sheet, side))))
            }
            Self::Booklet { reading, signature, duplex, creep } => Either::Right(
                pages
                    .chunks(signature.map_or(pages.len().max(1), |sheets| sheets.get().saturating_mul(4)))
                    .flat_map(move |pages| {
                        let leaves = pages.len().div_ceil(4);
                        let page = move |index: usize| pages.get(index).copied().flatten();
                        (0..leaves).map(move |depth| {
                            let first = 2 * depth;
                            let last = leaves * 4 - 1 - first;
                            let pairs = [[last, first].map(page), [first + 1, last - 1].map(page)];
                            (pairs, creep * depth as f64)
                        })
                    })
                    .enumerate()
                    .map(move |(index, (pairs, shift))| stock(NonZero::<usize>::MIN.strict_add(index)).booklet(reading, duplex, pairs, shift)),
            ),
        };
        Imposition::plan(source, sheets)
    }
}

impl Stock {
    fn area(self, turn: Transform) -> Result<Rect, LayoutError> {
        let sheet = Rect::from_pos_size(Point::zero(), self.size);
        let area = pad(sheet, self.margins.map(core::ops::Neg::neg));
        intersect(area, bounds(area, turn)).filter(|_| positive(sheet) && positive(area) && contains_rect(sheet, area)).ok_or(LayoutError::Stock(self.size))
    }

    fn slot(self, page: Option<NonZero<usize>>, origin: Point, bleed: Sides<Abs>, offset: Point) -> Slot {
        let trim = Rect::from_pos_size(origin, self.trim);
        Slot { page, trim, clip: pad(trim, bleed), rotation: self.rotation, scale: self.scale, offset }
    }

    fn grid<I>(self, dimensions: Axes<NonZero<usize>>, gutter: Size, duplex: Option<Axis>, placements: impl Fn(usize) -> I) -> Result<Sheet<Slot>, LayoutError>
    where I: Iterator<Item = (Axes<usize>, Option<NonZero<usize>>)> {
        let reflection = match duplex {
            Some(Axis::X) => Transform { sx: Ratio::new(-1.0), tx: self.size.x, ..Transform::identity() },
            Some(Axis::Y) => Transform { sy: Ratio::new(-1.0), ty: self.size.y, ..Transform::identity() },
            None => Transform::identity(),
        };
        let area = self.area(reflection)?;
        let pitch = self.trim + self.bleed.sum_by_axis() + gutter;
        let extent = dimensions.zip_map(pitch, |count, pitch| pitch * count.get() as f64) - gutter;
        let grid = Rect::from_pos_size(area.min + ((area.size() - extent) / 2.0).to_point(), extent);
        (positive(grid) && contains_rect(area, grid)).then_some(()).ok_or(LayoutError::Fit { required: grid, area })?;

        let origin = grid.min + Point::new(self.bleed.left, self.bleed.top);
        let slots = |side| {
            placements(side).map(|(coordinates, page)| {
                let position = origin + coordinates.zip_map(pitch, |step, pitch| pitch * step as f64).to_point();
                self.slot(page, position, self.bleed, Point::zero())
            })
        };
        let front = slots(0).collect();
        let back = duplex.map(|axis| (axis, slots(1).map(|slot| Slot { trim: bounds(slot.trim, reflection), clip: bounds(slot.clip, reflection), ..slot }).collect()));
        Ok(Sheet { size: self.size, front, back })
    }

    fn booklet(self, reading: Dir, duplex: Axis, [front, back]: [[Option<NonZero<usize>>; 2]; 2], creep: Abs) -> Result<Sheet<Slot>, LayoutError> {
        let axis = reading.axis();
        let turn = (duplex != axis).then_some(Transform { tx: self.size.x, ty: self.size.y, ..Rotation::Half.transform() });
        let area = self.area(turn.unwrap_or_else(Transform::identity))?;
        let half = self.trim.to_point() / 2.0;
        let trim_area = pad(area, self.bleed.map(core::ops::Neg::neg));
        let area_center = ((area.min + area.max) / 2.0).max(trim_area.min + half).min(trim_area.max - half);
        let center = area_center.with(axis, self.size.get(axis) / 2.0);
        let along = |amount| Point::zero().with(axis, amount);
        let make = |page, direction: Dir| {
            let bleed = self.bleed.with(direction.start(), Abs::zero());
            let sign = direction.sign() as f64;
            self.slot(page, center - half + along(self.trim.get(axis) / 2.0 * sign), bleed, along(-creep * sign))
        };
        let slots = |[first, second]: [Option<NonZero<usize>>; 2]| [make(first, reading.inv()), make(second, reading)];
        let front = slots(front);
        let [left, right] = front;
        let spread = union(left.clip, right.clip);
        (positive(spread) && contains_rect(area, spread)).then_some(()).ok_or(LayoutError::Fit { required: spread, area })?;
        let back = slots(back);
        let back = match turn {
            None => back,
            Some(turn) => {
                let rotation = match self.rotation {
                    Rotation::Upright => Rotation::Half,
                    Rotation::Clockwise => Rotation::Counterclockwise,
                    Rotation::Half => Rotation::Upright,
                    Rotation::Counterclockwise => Rotation::Clockwise,
                };
                back.map(|slot| Slot { trim: bounds(slot.trim, turn), clip: bounds(slot.clip, turn), rotation, offset: -slot.offset, ..slot })
            }
        };
        Ok(Sheet { size: self.size, front: Box::new(front), back: Some((duplex, Box::new(back))) })
    }
}
