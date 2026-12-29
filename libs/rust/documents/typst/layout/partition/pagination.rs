use core::num::NonZero;

use typst::diag::SourceResult;
use typst::engine::Engine;
use typst::foundations::{Args, Construct, Content, NativeElement as _, Packed, Resolve as _, SequenceElem, Smart, StyleChain, elem};
use typst::introspection::Locator;
use typst::layout::{Abs, Axes, BlockElem, Dir, Fragment, Length, Region, Regions, Rel, Size, StackChild, StackElem};
use typst::text::TextElem;
use typst_utils::{Numeric as _, Scalar};

use super::{Allocation, Columns, Group, Plan, occupied_fragment};
use crate::layout::{Layout, occupied, occupied_bounds};

// --- [TYPES] ---------------------------------------------------------------------------

#[elem(Construct)]
pub(crate) struct PaginateElem {
    #[required]
    count: NonZero<u32>,
    #[required]
    minimum: Rel<Length>,
    #[required]
    height: Smart<Rel<Length>>,
    #[required]
    gap: Length,
    #[required]
    gutter: Length,
    #[required]
    #[internal]
    groups: Vec<(Group<Content, Content>, Scalar)>,
}

impl Construct for PaginateElem {
    fn construct(_: &mut Engine<'_>, args: &mut Args) -> SourceResult<Content> {
        let groups = args.expect::<Vec<Args>>("groups")?;
        let columns = args.expect("columns")?;
        let minimum = args.expect("minimum")?;
        let height = args.expect("height")?;
        let gap = args.expect("gap")?;
        let groups = groups
            .into_iter()
            .map(|mut group| {
                let body = match (stack(group.expect("records")?, gap), group.expect("span")?) {
                    (body, true) => Group::Band(body),
                    (body, false) => Group::Column(body),
                };
                let cost = Scalar::new(group.expect("cost")?);
                group.finish()?;
                Ok((body, cost))
            })
            .collect::<SourceResult<_>>()?;
        let element = Self::new(columns, minimum, height, gap, args.expect("gutter")?, groups);
        Ok(BlockElem::multi_layouter(Packed::new(element), paginate).pack())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Layout<'_, '_> {
    pub fn partition<'body>(
        &mut self,
        columns: Columns,
        mut regions: Regions<'_>,
        bodies: impl IntoIterator<Item = &'body Group<Content, Content>>,
        cost: impl Fn(&Allocation) -> f64,
    ) -> SourceResult<Plan> {
        let bodies = bodies
            .into_iter()
            .map(|group| {
                let (Group::Column(body) | Group::Band(body)) = group;
                (group, self.locator.next(&body.span()))
            })
            .collect::<Vec<_>>();
        let columns = columns.fit(regions.size.x, bodies.len(), Abs::zero());
        let width = match regions.size.x {
            available if available.is_finite() => columns.width(available),
            _ => {
                let natural = Region::new(regions.base(), Axes::splat(false));
                let width = bodies.iter().try_fold(columns.minimum.abs.max(Abs::zero()), |width, (group, locator)| -> SourceResult<_> {
                    let (Group::Column(body) | Group::Band(body)) = group;
                    let frame = Layout::new(self.engine, self.styles, locator.relayout()).frame(body, natural)?;
                    let measured = occupied_bounds(&frame).size().x;
                    Ok(width.max(match group {
                        Group::Band(_) => columns.width(measured),
                        Group::Column(_) => measured,
                    }))
                })?;
                regions.size.x = columns.span(width);
                width
            }
        };
        let expand = Axes::new(true, false);
        let narrow = Region::new(Size::new(width, regions.full), expand);
        let wide = Regions { size: regions.base(), expand, ..regions };
        let measured = bodies
            .into_iter()
            .map(|(group, locator)| {
                let (body, frame) = match group {
                    Group::Column(body) => (body, Some(occupied(Layout::new(self.engine, self.styles, locator.relayout()).frame(body, narrow)?))),
                    Group::Band(body) => (body, None),
                };
                Ok((body, locator, frame))
            })
            .collect::<SourceResult<Vec<_>>>()?;
        let full = match regions.full {
            height if height.is_finite() => height,
            _ => measured.iter().filter_map(|(_, _, frame)| frame.as_ref().map(|frame| frame.height() + columns.gap)).sum::<Abs>() - columns.gap,
        };
        let limit = columns.height.map_or(full, |height| height.relative_to(full).min(full));
        let groups = measured
            .into_iter()
            .map(|(body, locator, frame)| match frame {
                Some(frame) if width.fits(frame.width()) && limit.fits(frame.height()) => Ok(Group::Column(frame)),
                _ => Layout::new(self.engine, self.styles, locator).fragment(body, wide).map(occupied_fragment).map(Group::Band),
            })
            .collect::<SourceResult<Vec<_>>>()?;
        Ok(columns.place(regions, &groups, &cost))
    }
}

fn paginate(flow: &Packed<PaginateElem>, engine: &mut Engine<'_>, locator: Locator<'_>, styles: StyleChain<'_>, regions: Regions<'_>) -> SourceResult<Fragment> {
    let columns = Columns {
        count: flow.count,
        minimum: flow.minimum.resolve(styles),
        gutter: flow.gutter.resolve(styles),
        gap: flow.gap.resolve(styles),
        height: flow.height.custom().map(|height| height.resolve(styles)),
        direction: styles.resolve(TextElem::dir),
    };
    Layout::new(engine, styles, locator).partition(columns, regions, flow.groups.iter().map(|(body, _)| body), |cut| flow.groups[cut.groups.start].1.get()).map(|plan| plan.fragment)
}

fn stack(records: Vec<Content>, gap: Length) -> Content {
    match <[_; 1]>::try_from(records) {
        Ok([body]) => body,
        Err(records) => {
            let children = records
                .into_iter()
                .map(|record| {
                    let span = record.span();
                    let sequence = Packed::new(SequenceElem::new(vec![record])).spanned(span);
                    let block = BlockElem::multi_layouter(sequence, |content, engine, locator, styles, regions| {
                        Layout::new(engine, styles, locator).fragment(content.pack_ref(), regions).map(occupied_fragment)
                    });
                    StackChild::Block(block.pack().spanned(span))
                })
                .collect();
            StackElem::new(children).with_dir(Dir::TTB).with_spacing(Some(gap.into())).pack()
        }
    }
}
