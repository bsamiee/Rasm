use core::ops::Range;
use core::{iter, mem};

use itertools::Itertools as _;
use kurbo::{Affine, Point, Rect, Size};
use nonempty_collections::{NEVec, nev};
use rasm_drafting::DraftingError;
use rasm_drafting::text::{Block, Typesetter};
use rasm_drawing::text::{Baseline, GlyphRun, Text};
use rasm_drawing::{Element, LineworkError, Placement, transform};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FRAGMENTS]

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Break {
    #[default]
    Column { penalty: u16 = 0, before: usize = 0, after: usize = 0 },
    Keep,
    Page,
}

#[derive(Debug, Clone)]
pub struct Fragment<T> {
    pub size: Size,
    pub content: T,
    pub after: Break,
}

impl<T> Fragment<T> {
    #[must_use]
    pub const fn new(size: Size, content: T) -> Self { Self { size, content, after: Break::Column { .. } } }

    #[must_use]
    pub fn map<U>(self, convert: impl FnOnce(T) -> U) -> Fragment<U> { Fragment { size: self.size, content: convert(self.content), after: self.after } }
}

// --- [PAGINATION]

#[derive(Debug, Clone)]
pub struct Regions {
    pub mut(self) size: Size,
    pub mut(self) origins: NEVec<NEVec<Point>>,
}

impl Regions {
    pub fn new(size: Size, origins: NEVec<Point>) -> Result<Self, PaginationError> { Self::repeating(size, nev![origins]) }

    pub fn repeating(size: Size, origins: NEVec<NEVec<Point>>) -> Result<Self, PaginationError> {
        origins.iter().enumerate().try_for_each(|(page, columns)| {
            columns.iter().enumerate().try_for_each(|(column, origin)| {
                let area = Rect::new(origin.x, origin.y, origin.x + size.width, origin.y + size.height);
                (area.is_finite() && area.width() > 0.0 && area.height() > 0.0).then_some(()).ok_or(PaginationError::Region { page, column, area })
            })
        })?;
        Ok(Self { size, origins })
    }
}

#[derive(Debug, Clone)]
pub struct Positioned<T> {
    pub column: usize,
    pub area: Rect,
    pub content: T,
}

impl<T> Positioned<T> {
    pub fn into_elements(self, draw: impl FnOnce(T) -> Vec<Element>) -> Result<Vec<Element>, NEVec<LineworkError>> {
        let placement = Placement::try_new(Affine::translate(self.area.origin().to_vec2())).map_err(|error| nev![error])?;
        transform(draw(self.content), placement)
    }
}

#[derive(Debug, thiserror::Error)]
pub enum PaginationError {
    #[error("flow region {column} on template page {page} has invalid bounds {area}")]
    Region { page: usize, column: usize, area: Rect },
    #[error("fragment {index} with size {size} does not fit a region of size {region}")]
    Fragment { index: usize, size: Size, region: Size },
    #[error("no allowed breaks fit fragments {}..{} into regions of height {height}", fragments.start, fragments.end)]
    Breaks { fragments: Range<usize>, height: f64 },
}

#[derive(Debug, Clone, Copy, Default)]
struct Cut {
    end: usize,
    columns: usize,
    cost: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAGE_FLOW]

pub fn paginate<T>(regions: &Regions, fragments: impl IntoIterator<Item = Fragment<T>>) -> Result<Vec<Vec<Positioned<T>>>, PaginationError> {
    let Regions { size: region, origins } = regions;
    let sections = fragments
        .into_iter()
        .enumerate()
        .scan(0, |start, (index, fragment)| {
            let section = *start;
            (fragment.after == Break::Page).then(|| *start = index + 1);
            Some((section, index, fragment))
        })
        .chunk_by(|(section, ..)| *section);
    let mut pattern = origins.iter().cycle();
    sections.into_iter().try_fold(Vec::new(), |mut pages, (start, section)| {
        let items = section
            .map(|(_, index, fragment)| {
                let size = fragment.size;
                (size.is_finite() && (0.0..=region.width).contains(&size.width) && (0.0..=region.height).contains(&size.height)).then_some(fragment).ok_or(PaginationError::Fragment {
                    index,
                    size,
                    region: *region,
                })
            })
            .collect::<Result<Vec<_>, _>>()?;
        let counts = cuts(&items, region.height).ok_or(PaginationError::Breaks { fragments: start..start + items.len(), height: region.height })?;
        let (mut items, mut counts) = (items.into_iter(), counts.into_iter().peekable());
        pages.extend(iter::from_fn(|| {
            counts.peek()?;
            Some(place(&mut items, &mut counts, pattern.next()?))
        }));
        Ok(pages)
    })
}

fn cuts<T>(fragments: &[Fragment<T>], capacity: f64) -> Option<Vec<usize>> {
    let height = |group: &[Fragment<T>]| group.iter().map(|fragment| fragment.size.height).sum::<f64>();
    match height(fragments) {
        total if total <= capacity => Some(vec![fragments.len()]),
        _ => {
            let groups = fragments
                .split_inclusive(|fragment| fragment.after != Break::Keep)
                .scan(0, |end, group| {
                    *end += group.len();
                    group.last().map(|fragment| (*end, height(group), fragment.after))
                })
                .collect::<Vec<_>>();
            balanced_cuts(&groups, capacity)
        }
    }
}

fn balanced_cuts(groups: &[(usize, f64, Break)], capacity: f64) -> Option<Vec<usize>> {
    let length = groups.len();
    let mut best = vec![None; length + 1];
    best[length] = Some(Cut::default());
    let boundary = |start: usize| start.checked_sub(1).map_or(0, |index| groups[index].0);
    (0..length).rev().for_each(|start| {
        let (offset, after) = match start.checked_sub(1).map(|index| groups[index]) {
            Some((offset, _, Break::Column { after, .. })) => (offset, after),
            Some((offset, _, Break::Keep | Break::Page)) => (offset, 0),
            None => (0, 0),
        };
        let choice = groups[start..]
            .iter()
            .enumerate()
            .scan(0.0, |height, (index, &(last, depth, ending))| {
                *height += depth;
                Some((start + index + 1, last - offset, ending, *height))
            })
            .take_while(|&(_, _, _, height)| height <= capacity)
            .filter_map(|(end, count, ending, height)| {
                let (penalty, before) = match ending {
                    _ if end == length => (0, 0),
                    Break::Column { penalty, before, .. } => (penalty, before),
                    Break::Keep | Break::Page => None?,
                };
                let tail = best[end].filter(|_| count >= before.max(after))?;
                let slack = (capacity - height) / capacity;
                Some(Cut { end, columns: tail.columns + 1, cost: slack.mul_add(slack, tail.cost + f64::from(penalty) / f64::from(u16::MAX)) })
            })
            .min_by(|left, right| left.columns.cmp(&right.columns).then_with(|| left.cost.total_cmp(&right.cost)).then_with(|| left.end.cmp(&right.end)));
        best[start] = choice;
    });

    best.first().copied().flatten().map(|_| {
        iter::successors(Some(0), |&start| best[start].map(|cut| cut.end).filter(|&end| end < length)).filter_map(|start| best[start].map(|cut| boundary(cut.end) - boundary(start))).collect()
    })
}

fn place<T>(items: &mut impl Iterator<Item = Fragment<T>>, counts: &mut impl Iterator<Item = usize>, origins: &NEVec<Point>) -> Vec<Positioned<T>> {
    iter::zip(origins.iter(), counts).enumerate().fold(Vec::new(), |mut page, (column, (origin, count))| {
        page.extend(items.by_ref().take(count).scan(origin.y, |bottom, Fragment { size, content, .. }| {
            let next = *bottom + size.height;
            let top = mem::replace(bottom, next);
            Some(Positioned { column, area: Rect::new(origin.x, top, origin.x + size.width, *bottom), content })
        }));
        page
    })
}

// --- [PARAGRAPHS]

pub fn paragraph(typesetter: &mut Typesetter, text: Text, [orphans, widows]: [usize; 2]) -> Result<Vec<Fragment<Vec<GlyphRun>>>, NEVec<DraftingError>> {
    let Block { extent, runs } = typesetter.typeset(&Text { placement: Placement::default(), baseline: Baseline::Top, ..text })?;
    let blank = (runs.is_empty() && extent.height() > 0.0).then(|| Fragment::new(extent.size(), Vec::new()));
    let lines = runs.into_iter().chunk_by(|run| run.placement.translation().y);
    let mut lines = lines.into_iter().map(|(baseline, group)| (baseline, group.collect::<Vec<_>>())).peekable();
    let first = lines.peek().map_or(extent.y0, |(baseline, _)| *baseline);
    let mut top = extent.y0;
    let fragments = iter::from_fn(|| {
        let (_, line) = lines.next()?;
        let bottom = lines.peek().map_or(extent.y1, |(next, _)| extent.y0 + (next - first));
        let y = mem::replace(&mut top, bottom);
        let origin = Affine::translate((-extent.x0, -y));
        let size = Size::new(extent.width(), bottom - y);
        let content = line
            .into_iter()
            .map(|run| {
                let placement = Placement::try_new(origin * *run.placement).map_err(DraftingError::from)?;
                Ok(GlyphRun { placement, ..run })
            })
            .collect::<Result<Vec<_>, DraftingError>>()
            .map_err(|error| nev![error]);
        Some(content.map(|content| Fragment::new(size, content)))
    })
    .chain(blank.map(Ok))
    .collect::<Result<Vec<_>, _>>()?;

    let count = fragments.len();
    Ok(fragments
        .into_iter()
        .enumerate()
        .map(|(index, fragment)| Fragment {
            after: match index + 1 {
                end if end == count => Break::default(),
                end if end >= orphans && count - end >= widows => Break::Column { before: orphans, after: widows, .. },
                _ => Break::Keep,
            },
            ..fragment
        })
        .collect())
}
