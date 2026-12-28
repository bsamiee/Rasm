use core::num::NonZero;
use core::ops::Range;
use core::{array, iter};

use hayro_syntax::object::dict::keys::{
    ARTIFACT, BLEED_BOX, C0, C1, CATALOG, COLORSPACE, CONTENTS, COUNT, DEVICE_CMYK, DOMAIN, EXTENSIONS, FUNCTION_TYPE, KIDS, MEDIA_BOX, N, OCPROPERTIES, PAGE, PAGES, PARENT, RESOURCES, ROOT, SEPARATION, TRIM_BOX, TYPE, XOBJECT,
};
use itertools::Itertools as _;
use kurbo::{Affine, Axis, Line, Point, Rect, Size, Vec2};
use lopdf::content::{Content, Operation};
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary};
use nonempty_collections::NEVec;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::conformance::OutputIntent;
use crate::objects::place;
use crate::placement::{Boundary, Fit, Imported, Placement, area, import_pages, register};
use crate::{Document, PdfError};

// --- [MODULES] --------------------------------------------------------------------------

mod intent;
pub mod parts;
#[cfg(feature = "separations")]
pub mod preview;
pub mod processing;
#[cfg(feature = "separations")]
pub mod separations;

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Grid {
    pub mut(self) area: Rect,
    pub mut(self) columns: NonZero<usize>,
    pub mut(self) rows: NonZero<usize>,
    pub mut(self) cell: Size,
    gutter: Vec2,
}

impl Grid {
    pub fn new(bounds: Rect, [columns, rows]: [NonZero<usize>; 2], gutter: Vec2) -> Result<Self, PdfError> {
        let bounds = area(bounds)?;
        let side = |available: f64, count: NonZero<usize>, gap: f64| (available - (count.get() - 1) as f64 * gap) / count.get() as f64;
        let cell = area(Size::new(side(bounds.width(), columns, gutter.x), side(bounds.height(), rows, gutter.y)).to_rect())?.size();
        (columns.checked_mul(rows).is_some() && gutter.is_finite() && gutter.x >= 0.0 && gutter.y >= 0.0)
            .then_some(Self { area: bounds, columns, rows, cell, gutter })
            .ok_or(PdfError::Area(bounds))
    }

    pub fn fit(available: Rect, cell: Size, gutter: Vec2) -> Result<Self, PdfError> {
        let available = area(available)?;
        area(cell.to_rect())?;
        let fits = |span: f64, side: f64, gap: f64| {
            let count = 1.0 + (span - side) / (side + gap);
            NonZero::new(count.to_int_saturating::<usize>())
                .filter(|_| span >= side && gap >= 0.0 && gap.is_finite() && count.is_finite() && count < usize::MAX as f64)
                .ok_or(PdfError::Area(available))
        };
        let columns = fits(available.width(), cell.width, gutter.x)?;
        let rows = fits(available.height(), cell.height, gutter.y)?;
        let span = Size::new(column_span(columns, cell.width, gutter.x), column_span(rows, cell.height, gutter.y));
        Self::new(Rect::from_center_size(available.center(), span), [columns, rows], gutter)
    }

    pub fn cells(self) -> impl ExactSizeIterator<Item = Rect> + Clone {
        let Self { area: bounds, columns, rows, cell, gutter } = self;
        (0..columns.get() * rows.get()).map(move |index| {
            let [column, row] = [(index % columns.get()) as f64, (index / columns.get()) as f64];
            let offset = Vec2::new(column.mul_add(cell.width, column * gutter.x), row.mul_add(cell.height, row * gutter.y));
            Rect::from_origin_size(bounds.origin() + offset, cell)
        })
    }

    pub fn arrange<'document>(
        self,
        pages: impl IntoIterator<Item = Option<Placement<'document>>>,
        fit: Fit,
    ) -> Result<Vec<Vec<Placement<'document>>>, PdfError> {
        let cells = self.cells();
        let sheets = pages.into_iter().chunks(cells.len());
        sheets
            .into_iter()
            .map(|pages| {
                iter::zip(pages, cells.clone())
                    .filter_map(|(placement, cell)| placement.map(|placement| (placement, cell)))
                    .map(|(placement, cell)| {
                        let clip = Some(placement.clip.map_or(cell, |window| cell.intersect(window)));
                        placement.centered(Boundary::Trim, cell, fit).map(|placement| Placement { clip, ..placement })
                    })
                    .collect()
            })
            .collect()
    }

    #[must_use]
    pub fn fold(self, folds: &[Fold], back_flip: Axis) -> Option<[impl ExactSizeIterator<Item = Panel> + Clone; 2]> {
        let dimensions @ [columns, rows] = [self.columns.get(), self.rows.get()];
        let panels = columns * rows;
        panels.checked_mul(2)?;
        folds
            .iter()
            .try_fold(dimensions, |mut remaining, fold| {
                let (axis, _) = fold.direction();
                let span = remaining[axis];
                remaining[axis] = span / 2;
                (span > 1 && span.is_multiple_of(2)).then_some(remaining)
            })
            .filter(|remaining| *remaining == [1, 1])?;
        Some(array::from_fn(|face| {
            let [flip_x, flip_y] = match back_flip {
                Axis::Horizontal => [face, 0],
                Axis::Vertical => [0, face],
            };
            (0..panels).map(move |index| {
                let position = [(index % columns).abs_diff(flip_x * (columns - 1)), (index / columns).abs_diff(flip_y * (rows - 1))];
                let (depth, [horizontal, vertical]) = folded_panel(dimensions, position, folds);
                Panel {
                    page: 2 * (panels - 1 - depth) + (usize::from(horizontal ^ vertical) ^ face),
                    transform: Affine::scale(1.0 - 2.0 * f64::from(u8::from(vertical ^ (flip_y != 0)))),
                }
            })
        }))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fold {
    LeftOverRight,
    RightOverLeft,
    TopOverBottom,
    BottomOverTop,
}

impl Fold {
    const fn direction(self) -> (usize, bool) {
        match self {
            Self::LeftOverRight => (0, true),
            Self::RightOverLeft => (0, false),
            Self::TopOverBottom => (1, true),
            Self::BottomOverTop => (1, false),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Panel {
    pub page: usize,
    pub transform: Affine,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Leaf {
    pub front: [Option<usize>; 2],
    pub back: [Option<usize>; 2],
    pub depth: usize,
}

#[derive(Debug, Clone, Copy, Default)]
pub enum Intent<'profile> {
    #[default]
    Preserve,
    Assign(&'profile OutputIntent),
    Omit,
}

#[derive(Debug, Clone)]
pub struct Sheet<'document> {
    pub size: Size,
    pub placements: Vec<Placement<'document>> = Vec::new(),
    pub trim: Option<Rect> = None,
    pub bleed: Option<Rect> = None,
    pub marks: Option<(StrictlyPositiveFinite, Vec<Line>)> = None,
    pub intent: Intent<'document> = Intent::Preserve,
}

// --- [PLANNING] -------------------------------------------------------------------------

pub fn booklet(pages: Range<usize>, sheets_per_signature: NonZero<usize>) -> impl Iterator<Item = Leaf> {
    let capacity = sheets_per_signature.get().saturating_mul(4);
    (pages.start..pages.end).step_by(capacity).flat_map(move |start| {
        let length = (pages.end - start).min(capacity);
        let leaves = length.div_ceil(4);
        (0..leaves).map(move |depth| {
            let outside = (leaves - 1 - depth) * 4;
            let inside = depth * 2;
            let last = outside + inside + 3;
            let selected = |offset| (offset < length).then_some(start.saturating_add(offset));
            Leaf { front: [selected(last), selected(inside)], back: [selected(inside + 1), selected(last - 1)], depth }
        })
    })
}

fn folded_panel(dimensions: [usize; 2], position: [usize; 2], folds: &[Fold]) -> (usize, [bool; 2]) {
    let (_, _, depth, mirrored) =
        folds.iter().enumerate().fold((dimensions, position, 0, [false; 2]), |(mut dimensions, mut position, depth, mut mirrored), (step, fold)| {
            let (axis, from_start) = fold.direction();
            dimensions[axis] /= 2;
            let half = dimensions[axis];
            let offset = position[axis] % half;
            let depth = match (position[axis] < half, from_start) {
                (true, true) | (false, false) => {
                    position[axis] = half - 1 - offset;
                    mirrored[axis] = !mirrored[axis];
                    (2 << step) - 1 - depth
                }
                (true, false) | (false, true) => {
                    position[axis] = offset;
                    depth
                }
            };
            (dimensions, position, depth, mirrored)
        });
    (depth, mirrored)
}

#[must_use]
pub fn crop_marks(trim: Rect, offset: PositiveFinite, length: StrictlyPositiveFinite) -> [Line; 8] {
    let Rect { x0, y0, x1, y1 } = trim.abs();
    let corners = [(Point::new(x0, y0), [-1.0, -1.0]), (Point::new(x1, y0), [1.0, -1.0]), (Point::new(x0, y1), [-1.0, 1.0]), (Point::new(x1, y1), [1.0, 1.0])];
    array::from_fn(|index| {
        let (corner, [horizontal, vertical]) = corners[index / 2];
        let direction = [Vec2::new(horizontal, 0.0), Vec2::new(0.0, vertical)][index % 2];
        Line::new(corner + direction * offset.get(), corner + direction * (offset.get() + length.get()))
    })
}

// --- [WRITING] --------------------------------------------------------------------------

pub fn impose(sheets: &NEVec<Sheet<'_>>) -> Result<Document, PdfError> {
    Document::from_structure(imposed(sheets)?.0)
}

pub(crate) fn imposed(sheets: &NEVec<Sheet<'_>>) -> Result<(lopdf::Document, Vec<ObjectId>), PdfError> {
    let mut output = lopdf::Document::new();
    let artwork = import_pages(&mut output, None, sheets.iter().flat_map(|sheet| &sheet.placements))?;
    output.version.clone_from(&artwork.version);
    let parent = output.try_new_object_id()?;
    let kids = sheets.iter().map(|sheet| write_sheet(&mut output, sheet, parent, &artwork)).collect::<Result<Vec<_>, _>>()?;
    let count = i64::try_from(kids.len()).map_err(lopdf::Error::from)?;
    output.set_object(parent, dictionary! { TYPE => Object::Name(PAGES.to_vec()), KIDS => kids.iter().copied().map(Object::Reference).collect::<Vec<_>>(), COUNT => count });
    let mut catalog = dictionary! { TYPE => Object::Name(CATALOG.to_vec()), PAGES => parent };
    place(&mut catalog, EXTENSIONS, artwork.extensions);
    place(&mut catalog, OCPROPERTIES, artwork.properties.map(Object::Dictionary));
    let root = output.try_add_object(catalog)?;
    output.trailer.set(ROOT, root);
    intent::write(&mut output, sheets, &kids)?;
    drop(output.prune_objects());
    Ok((output, kids))
}

fn write_sheet(
    output: &mut lopdf::Document,
    sheet: &Sheet<'_>,
    parent: ObjectId,
    artwork: &Imported,
) -> Result<ObjectId, PdfError> {
    let media = area(sheet.size.to_rect())?;
    let pdf = Affine::FLIP_Y.then_translate(Vec2::new(0.0, sheet.size.height));
    let to_user = |bounds: Rect| area(bounds).map(|bounds| pdf.transform_rect_bbox(bounds));
    let mut sheet_resource = Dictionary::new();
    let mut operations = Vec::new();
    sheet.placements.iter().try_for_each(|placement| {
        let name = register(&mut sheet_resource, artwork.form(placement)?)?;
        operations.extend(placement.paint(pdf, name)?);
        Ok::<_, PdfError>(())
    })?;
    let mut resources = dictionary! { XOBJECT => sheet_resource };
    sheet.marks.as_ref().filter(|(_, lines)| !lines.is_empty()).map(|(stroke, lines)| registration(&mut resources, &mut operations, *stroke, lines.iter().map(|line| pdf * *line))).transpose()?;
    let mut stream = Stream::new(Dictionary::new(), Content { operations }.encode()?);
    stream.compress()?;
    let contents = output.try_add_object(stream)?;
    let mut page = dictionary! { TYPE => Object::Name(PAGE.to_vec()), PARENT => parent, MEDIA_BOX => edges(media), RESOURCES => resources, CONTENTS => contents };
    [(TRIM_BOX, sheet.trim), (BLEED_BOX, sheet.bleed)].into_iter().try_for_each(|(boundary, bounds)| {
        let bounds = bounds.map(|bounds| {
            media.contains_rect(bounds).then(|| to_user(bounds)).ok_or(PdfError::Area(bounds))?
        }).transpose()?;
        place(&mut page, boundary, bounds.map(|bounds| Object::Array(edges(bounds))));
        Ok::<_, PdfError>(())
    })?;
    output.try_add_object(page).map_err(PdfError::from)
}

fn registration(
    resources: &mut Dictionary,
    operations: &mut Vec<Operation>,
    stroke: StrictlyPositiveFinite,
    lines: impl IntoIterator<Item = Line>,
) -> Result<(), PdfError> {
    let process = vec![
        Object::Name(SEPARATION.to_vec()),
        Object::from("All"),
        Object::Name(DEVICE_CMYK.to_vec()),
        Object::Dictionary(dictionary! { FUNCTION_TYPE => 2, DOMAIN => vec![Object::from(0), Object::from(1)], C0 => vec![Object::from(0); 4], C1 => vec![Object::from(1); 4], N => 1 }),
    ];
    resources.set(COLORSPACE, dictionary! { "Registration" => process });
    operations.extend([
        Operation::new("q", Vec::new()),
        Operation::new("BMC", vec![Object::Name(ARTIFACT.to_vec())]),
        Operation::new("CS", vec![Object::from("Registration")]),
        Operation::new("SCN", vec![Object::from(1)]),
        Operation::new("w", vec![Object::Real(stroke.get())]),
    ]);
    lines.into_iter().try_for_each(|line| {
        [line.p0, line.p1].into_iter().all(|point| point.is_finite()).then_some(()).ok_or(PdfError::Area(Rect::from_points(line.p0, line.p1)))?;
        operations.extend(iter::zip(["m", "l"], [line.p0, line.p1]).map(|(op, Point { x, y })| Operation::new(op, vec![x.into(), y.into()])));
        Ok::<_, PdfError>(())
    })?;
    operations.extend(["S", "EMC", "Q"].map(|op| Operation::new(op, Vec::new())));
    Ok(())
}

// --- [GEOMETRY] -------------------------------------------------------------------------

fn column_span(count: NonZero<usize>, side: f64, gap: f64) -> f64 {
    (count.get() as f64).mul_add(side, (count.get() - 1) as f64 * gap)
}

fn edges(Rect { x0, y0, x1, y1 }: Rect) -> Vec<Object> {
    [x0, y0, x1, y1].map(Object::from).into()
}

