use core::num::NonZero;

use itertools::Either;
use typst::layout::{Abs, Axes, Axis, Dir, Point, Ratio, Rect, Sides, Size, Transform};
use typst::utils::Get as _;
use typst_layout::PagedDocument;

use super::{Imposition, ImpositionError, Layout, Rotation, Sheet, Slot, Stock, bounds, contains_rect, intersection, pad, positive};

impl Layout {
    pub fn impose<'source>(self, source: &'source PagedDocument, pages: &[Option<NonZero<usize>>], mut stock: impl FnMut(NonZero<usize>) -> Stock) -> Result<Imposition<'source>, ImpositionError> {
        let sheets = match self {
            Self::Grid { dimensions, reading, gutter, duplex, cut_and_stack } => {
                let sides = usize::from(duplex.is_some()) + 1;
                let cells = dimensions.x.get().checked_mul(dimensions.y.get()).ok_or(ImpositionError::Grid(dimensions))?;
                let count = pages.len().div_ceil(cells.checked_mul(sides).ok_or(ImpositionError::Grid(dimensions))?);
                let order = move |sheet, side, cell| match cut_and_stack {
                    true => (cell * count + sheet) * sides + side,
                    false => (sheet * sides + side) * cells + cell,
                };
                Either::Left((0..count).map(move |index| {
                    stock(NonZero::<usize>::MIN.strict_add(index)).grid(dimensions, reading, gutter, duplex, |back, cell| {
                        pages.get(order(index, usize::from(back), cell)).copied().flatten()
                    })
                }))
            }
            Self::Booklet { reading, signature, duplex, creep } => {
                Either::Right(pages.chunks(signature.map_or(pages.len().max(1), |sheets| sheets.get().saturating_mul(4))).flat_map(move |pages| {
                    let leaves = pages.len().div_ceil(4);
                    (0..leaves).map(move |depth| {
                        let first = 2 * depth;
                        let last = leaves * 4 - 1 - first;
                        let pairs = [[last, first], [first + 1, last - 1]].map(|side| side.map(|index| pages.get(index).copied().flatten()));
                        (pairs, creep * depth as f64)
                    })
                }).enumerate().map(move |(index, (pairs, shift))| {
                    stock(NonZero::<usize>::MIN.strict_add(index)).booklet(reading, duplex, pairs, shift)
                }))
            }
        };
        Imposition::plan(source, sheets)
    }
}

impl Stock {
    fn area(self, turn: Transform) -> Result<Rect, ImpositionError> {
        let sheet = Rect::from_pos_size(Point::zero(), self.size);
        let area = pad(sheet, self.margins.map(core::ops::Neg::neg));
        (positive(sheet) && positive(area) && contains_rect(sheet, area)).then(|| intersection(area, bounds(area, turn))).ok_or(ImpositionError::Stock(self.size))
    }

    fn slot(self, page: Option<NonZero<usize>>, origin: Point, bleed: Sides<Abs>, offset: Point) -> Slot {
        let trim = Rect::from_pos_size(origin, self.trim);
        Slot { page, trim, clip: pad(trim, bleed), rotation: self.rotation, scale: self.scale, offset }
    }

    fn grid(self, dimensions: Axes<NonZero<usize>>, reading: Dir, gutter: Size, duplex: Option<Axis>, page: impl Fn(bool, usize) -> Option<NonZero<usize>>) -> Result<Sheet<Slot>, ImpositionError> {
        let reflection = match duplex {
            Some(Axis::X) => Transform { sx: Ratio::new(-1.0), tx: self.size.x, ..Transform::identity() },
            Some(Axis::Y) => Transform { sy: Ratio::new(-1.0), ty: self.size.y, ..Transform::identity() },
            None => Transform::identity(),
        };
        let area = self.area(reflection)?;
        let pitch = self.trim + self.bleed.sum_by_axis() + gutter;
        let extent = dimensions.zip_map(pitch, |count, pitch| pitch * count.get() as f64) - gutter;
        let grid = Rect::from_pos_size(area.min + ((area.size() - extent) / 2.0).to_point(), extent);
        (positive(grid) && contains_rect(area, grid)).then_some(()).ok_or(ImpositionError::Fit { required: grid, area })?;

        let steps = dimensions.map(NonZero::get);
        let run = dimensions.get(reading.axis());
        let front = (0..steps.x * steps.y).map(|index| {
            let cell = index % run;
            let primary = match reading.is_positive() { true => cell, false => run.get() - 1 - cell };
            let secondary = index / run;
            let coordinates = match reading.axis() { Axis::X => Axes::new(primary, secondary), Axis::Y => Axes::new(secondary, primary) };
            let origin = grid.min + coordinates.zip_map(pitch, |step, pitch| pitch * step as f64).to_point() + Point::new(self.bleed.left, self.bleed.top);
            self.slot(page(false, index), origin, self.bleed, Point::zero())
        }).collect::<Box<[_]>>();
        let back = duplex.map(|axis| {
            (axis, front.iter().enumerate().map(|(index, &slot)| Slot {
                page: page(true, index), trim: bounds(slot.trim, reflection), clip: bounds(slot.clip, reflection), ..slot
            }).collect())
        });
        Ok(Sheet { size: self.size, front, back })
    }

    fn booklet(self, reading: Dir, duplex: Axis, [front, back]: [[Option<NonZero<usize>>; 2]; 2], creep: Abs) -> Result<Sheet<Slot>, ImpositionError> {
        let axis = reading.axis();
        let turn = match duplex == axis {
            true => Transform::identity(),
            false => Transform { tx: self.size.x, ty: self.size.y, ..Rotation::Half.transform() },
        };
        let area = self.area(turn)?;
        let half = self.trim.to_point() / 2.0;
        let trim_area = pad(area, self.bleed.map(core::ops::Neg::neg));
        let area_center = ((area.min + area.max) / 2.0).max(trim_area.min + half).min(trim_area.max - half);
        let center = match axis {
            Axis::X => Point::new(self.size.x / 2.0, area_center.y),
            Axis::Y => Point::new(area_center.x, self.size.y / 2.0),
        };
        let along = |amount| match axis { Axis::X => Point::with_x(amount), Axis::Y => Point::with_y(amount) };
        let make = |page, first| {
            let positive = first != reading.is_positive();
            let spine = axis.dir(!positive).end();
            let mut bleed = self.bleed;
            *bleed.get_mut(spine) = Abs::zero();
            let direction = match positive { true => 1.0, false => -1.0 };
            self.slot(page, center - half + along(self.trim.get(axis) / 2.0 * direction), bleed, along(-creep * direction))
        };
        let slots = |[first, second]: [Option<NonZero<usize>>; 2]| [make(first, true), make(second, false)];
        let front = slots(front);
        let [left, right] = front;
        let spread = Rect::new(left.clip.min.min(right.clip.min), left.clip.max.max(right.clip.max));
        (positive(spread) && contains_rect(area, spread)).then_some(()).ok_or(ImpositionError::Fit { required: spread, area })?;
        let back = slots(back);
        let back = match turn.is_identity() {
            true => back,
            false => {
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
