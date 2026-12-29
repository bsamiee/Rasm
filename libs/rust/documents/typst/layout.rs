use core::borrow::Borrow;

use typst::World;
use typst::comemo::Track as _;
use typst::diag::{SourceResult, Warned};
use typst::engine::{Engine, Route, Sink, Traced};
use typst::foundations::{Content, Context, Style, StyleChain, Target, TargetElem};
use typst::introspection::{Introspector, Locator, LocatorLink, SplitLocator};
use typst::layout::{Fragment, Frame, Point, Rect, Region, Regions, Size};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_syntax::Span;
use typst_utils::{LazyHash, Protected};

use self::geometry::union;
use crate::TypstError;
use crate::compilation::with_diagnostics;

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod curve;
pub(crate) mod frame;
pub(crate) mod geometry;
mod illustration;
pub mod partition;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(derive_more::Debug)]
pub struct Layout<'scope, 'world> {
    #[debug(skip)]
    engine: &'scope mut Engine<'world>,
    styles: StyleChain<'scope>,
    target: LazyHash<Style>,
    #[debug(skip)]
    locator: SplitLocator<'scope>,
}

impl<'scope, 'world> Layout<'scope, 'world> {
    #[must_use]
    pub fn new(engine: &'scope mut Engine<'world>, styles: StyleChain<'scope>, locator: Locator<'scope>) -> Self {
        Self { engine, styles, target: TargetElem::target.set(Target::Paged).wrap(), locator: locator.split() }
    }

    pub fn frame(&mut self, content: &Content, region: Region) -> SourceResult<Frame> {
        (self.engine.library.routines.layout_frame)(self.engine, content, self.locator.next(&content.span()), self.styles.chain(&self.target), region)
    }

    pub fn fragment(&mut self, content: &Content, regions: Regions<'_>) -> SourceResult<Fragment> {
        typst_layout::layout_fragment(self.engine, content, self.locator.next(&content.span()), self.styles.chain(&self.target), regions)
    }

    pub fn first_fit<T>(&mut self, available: Size, candidates: impl IntoIterator<Item = (T, Region, impl Borrow<Content>)>) -> SourceResult<Option<(T, Frame)>> {
        let locator = self.locator.next(&());
        let styles = self.styles.chain(&self.target);
        candidates
            .into_iter()
            .find_map(|(key, region, content)| {
                (self.engine.library.routines.layout_frame)(self.engine, content.borrow(), locator.relayout(), styles, region)
                    .map(|frame| {
                        let bounds = occupied_bounds(&frame);
                        available.fits(bounds.size()).then(|| (key, enclose(frame, bounds)))
                    })
                    .transpose()
            })
            .transpose()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn with_context<T>(world: &dyn DiagnosticWorld, introspector: &dyn Introspector, context: &Context<'_>, run: impl FnOnce(&mut Layout<'_, '_>) -> SourceResult<T>) -> Result<Warned<T>, TypstError> {
    let library = world.library();
    let traced = Traced::default();
    let mut sink = Sink::new();
    let compiler_world: &dyn World = world;
    let mut engine = Engine { world: compiler_world.track(), library, introspector: Protected::new(introspector.track()), traced: traced.track(), sink: sink.track_mut(), route: Route::default() };
    let link = context.location.map(|location| LocatorLink::measure(location, Span::detached()));
    let locator = link.as_ref().map_or_else(Locator::root, Locator::link);
    let styles = context.styles.unwrap_or_else(|| StyleChain::new(&library.styles));
    let output = run(&mut Layout::new(&mut engine, styles, locator)).and_then(|value| {
        let delayed = sink.delayed();
        delayed.is_empty().then_some(value).ok_or(delayed)
    });
    with_diagnostics(world, Warned { output, warnings: sink.warnings() })
}

pub(crate) fn occupied_bounds(frame: &Frame) -> Rect {
    let allocated = Rect::from_pos_size(Point::zero(), frame.size());
    ink_bounds(frame).map_or(allocated, |ink| union(allocated, ink))
}

pub(crate) fn occupied(frame: Frame) -> Frame {
    let bounds = occupied_bounds(&frame);
    enclose(frame, bounds)
}

pub(crate) fn enclose(frame: Frame, bounds: Rect) -> Frame {
    let offset = -bounds.min;
    match bounds.size() {
        size if offset == Point::zero() && size == frame.size() => frame,
        size => {
            let mut fitted = Frame::soft(size);
            _ = frame.has_baseline().then(|| fitted.set_baseline(frame.baseline() + offset.y));
            fitted.push_frame(offset, frame);
            fitted
        }
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use self::frame::ink_bounds;
pub use self::illustration::embed;
