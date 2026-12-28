use core::iter;
use core::num::NonZero;
use std::sync::OnceLock;

use typst::introspection::PagedPosition;
use typst::layout::{Abs, Axes, Axis, Dir, Point, Ratio, Rect, Sides, Size, Transform};
use typst::utils::Numeric as _;
use typst_layout::{Page, PagedDocument};
use typst_pdf::PdfOptions;

use crate::layout::geometry::intersect;

// --- [MODULES] -------------------------------------------------------------------------

mod layout;
mod render;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SHEET_LAYOUT]

#[derive(Debug, Clone)]
pub struct Sheet<T> {
    pub size: Size,
    pub front: Box<[T]>,
    pub back: Option<(Axis, Box<[T]>)>,
}

#[derive(Debug, Clone, Copy)]
pub struct Stock {
    pub size: Size,
    pub trim: Size,
    pub bleed: Sides<Abs> = Sides::new(Abs::zero(), Abs::zero(), Abs::zero(), Abs::zero()),
    pub margins: Sides<Abs> = Sides::new(Abs::zero(), Abs::zero(), Abs::zero(), Abs::zero()),
    pub rotation: Rotation = Rotation::Upright,
    pub scale: Option<Ratio> = None,
}

#[derive(Debug, Clone, Copy)]
pub enum Layout {
    Grid { dimensions: Axes<NonZero<usize>>, reading: Dir, gutter: Size, duplex: Option<Axis>, cut_and_stack: bool },
    Booklet { reading: Dir, signature: Option<NonZero<usize>>, duplex: Axis, creep: Abs },
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Rotation {
    #[default]
    Upright,
    Clockwise,
    Half,
    Counterclockwise,
}

impl Rotation {
    const fn transform(self) -> Transform {
        let one = Ratio::one();
        let negative = Ratio::new(-1.0);
        let zero = Ratio::zero();
        match self {
            Self::Upright => Transform::identity(),
            Self::Clockwise => Transform { sx: zero, sy: zero, kx: negative, ky: one, ..Transform::identity() },
            Self::Half => Transform::scale(negative, negative),
            Self::Counterclockwise => Transform { sx: zero, sy: zero, kx: one, ky: negative, ..Transform::identity() },
        }
    }
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum LayoutError {
    #[error("sheet size {0:?} must be positive and finite")]
    Stock(Size),
    #[error("trim {trim:?} and clip {clip:?} cannot be placed on this side")]
    Slot { trim: Rect, clip: Rect },
    #[error("source page {page} is unavailable ({count} pages)")]
    Page { page: NonZero<usize>, count: usize },
    #[error("source page {page} cannot be placed with scale {scale:?}")]
    Scale { page: NonZero<usize>, scale: Ratio },
    #[error("{required:?} of work does not fit the {area:?} imageable area")]
    Fit { required: Rect, area: Rect },
    #[error("grid dimensions {0:?} exceed the supported slot count")]
    Grid(Axes<NonZero<usize>>),
}

// --- [PAGE_PLACEMENT]

#[derive(Debug, Clone, Copy)]
pub struct Placement {
    pub page: Option<(NonZero<usize>, Transform)>,
    pub trim: Rect,
    pub clip: Rect,
}

#[derive(Debug, Clone, Copy)]
pub struct Slot {
    pub page: Option<NonZero<usize>>,
    pub trim: Rect,
    pub clip: Rect,
    pub rotation: Rotation = Rotation::Upright,
    pub scale: Option<Ratio> = None,
    pub offset: Point = Point::zero(),
}

impl Slot {
    fn place(self, stock: Rect, pages: &[Page]) -> Result<Placement, LayoutError> {
        let Self { page, trim, clip, rotation, scale, offset } = self;
        let invalid = LayoutError::Slot { trim, clip };
        (positive(trim) && positive(clip) && contains_rect(stock, trim) && contains_rect(stock, clip) && contains_rect(clip, trim)).then_some(()).ok_or(invalid)?;
        match page {
            None => Ok(Placement { page: None, trim, clip }),
            Some(page) => {
                let source = pages.get(page.get() - 1).ok_or(LayoutError::Page { page, count: pages.len() })?;
                let rotation = rotation.transform();
                let frame = Rect::from_pos_size(Point::zero(), source.frame.size());
                let turned = bounds(frame, rotation);
                let scale = scale.unwrap_or_else(|| {
                    let fit = trim.size().zip_map(turned.size(), |target, given| target / given);
                    Ratio::new(fit.x.min(fit.y).min(1.0))
                });
                (scale.get().is_finite() && scale > Ratio::zero()).then_some(()).ok_or(LayoutError::Scale { page, scale })?;
                let origin = trim.min + ((trim.size() - turned.size() * scale.get()) / 2.0).to_point() + offset - turned.min * scale.get();
                let transform = Transform::translate(origin.x, origin.y).pre_concat(Transform::scale(scale, scale)).pre_concat(rotation);
                let media = pad(frame, source.bleed);
                ((source.frame.size() + source.bleed.sum_by_axis()).is_finite() && origin.is_finite() && transform.invert().is_some()).then_some(()).ok_or(LayoutError::Scale { page, scale })?;
                let clip = intersect(clip, bounds(media, transform)).ok_or(LayoutError::Slot { trim, clip })?;
                Ok(Placement { page: Some((page, transform)), trim, clip })
            }
        }
    }
}

#[derive(Debug)]
pub struct Imposition<'source> {
    pub mut(self) sheets: Box<[Sheet<Placement>]>,
    source: &'source PagedDocument,
    document: OnceLock<PagedDocument>,
}

impl<'source> Imposition<'source> {
    pub fn new(source: &'source PagedDocument, sheets: impl IntoIterator<Item = Sheet<Slot>>) -> Result<Self, LayoutError> { Self::plan(source, sheets.into_iter().map(Ok)) }

    fn plan(source: &'source PagedDocument, sheets: impl Iterator<Item = Result<Sheet<Slot>, LayoutError>>) -> Result<Self, LayoutError> {
        let sheets = sheets
            .map(|sheet| {
                let Sheet { size, front, back } = sheet?;
                (size.is_finite() && size.all(|&side| side > Abs::zero())).ok_or(LayoutError::Stock(size))?;
                let stock = Rect::from_pos_size(Point::zero(), size);
                let place = |slots: Box<[Slot]>| slots.into_iter().map(|slot| slot.place(stock, source.pages())).collect::<Result<_, _>>();
                Ok(Sheet { size, front: place(front)?, back: back.map(|(flip, slots)| place(slots).map(|placements| (flip, placements))).transpose()? })
            })
            .collect::<Result<_, _>>()?;
        Ok(Self { sheets, source, document: OnceLock::new() })
    }

    pub fn positions(&self, source: PagedPosition) -> impl Iterator<Item = PagedPosition> {
        self.sides().enumerate().flat_map(move |(index, (_, placements))| {
            placements.iter().filter_map(move |placement| {
                let (_, transform) = placement.page.filter(|(page, _)| *page == source.page)?;
                let point = source.point.transform(transform);
                contains(placement.clip, point).then_some(PagedPosition { page: NonZero::<usize>::MIN.strict_add(index), point })
            })
        })
    }

    pub fn sources(&self, position: PagedPosition) -> impl Iterator<Item = PagedPosition> {
        self.sides().nth(position.page.get() - 1).into_iter().flat_map(|(_, placements)| placements.iter().rev()).filter_map(move |placement| {
            let (page, transform) = placement.page.filter(|_| contains(placement.clip, position.point))?;
            let point = position.point.transform(transform.invert()?);
            Some(PagedPosition { page, point })
        })
    }

    fn sides(&self) -> impl Iterator<Item = (Size, &[Placement])> {
        self.sheets.iter().flat_map(|sheet| iter::once((sheet.size, sheet.front.as_ref())).chain(sheet.back.iter().map(|(_, back)| (sheet.size, back.as_ref()))))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn press_options(options: PdfOptions) -> PdfOptions { PdfOptions { tagged: false, ..options } }

fn bounds(rect: Rect, rotation: Transform) -> Rect {
    let first = rect.min.transform(rotation);
    let opposite = rect.max.transform(rotation);
    Rect::new(first.min(opposite), first.max(opposite))
}

fn contains(rect: Rect, point: Point) -> bool { rect.min.min(point) == rect.min && rect.max.max(point) == rect.max }

fn contains_rect(outer: Rect, inner: Rect) -> bool { inner.min.x.fits(outer.min.x) && inner.min.y.fits(outer.min.y) && outer.max.x.fits(inner.max.x) && outer.max.y.fits(inner.max.y) }

fn pad(rect: Rect, sides: Sides<Abs>) -> Rect { Rect::new(rect.min - Point::new(sides.left, sides.top), rect.max + Point::new(sides.right, sides.bottom)) }

fn positive(rect: Rect) -> bool { rect.min.is_finite() && rect.max.is_finite() && rect.size().all(|&side| side > Abs::zero()) }
