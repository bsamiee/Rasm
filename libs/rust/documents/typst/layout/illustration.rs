use ecow::EcoString;
use typst::comemo::Tracked;
use typst::diag::{HintedStrResult, SourceResult, bail};
use typst::engine::Engine;
use typst::foundations::{Args, Construct, Content, Context, ContextElem, NativeElement as _, NativeFunc as _, Packed, Target, TargetElem, Value, elem, func};
use typst::layout::{BlockElem, Frame};
use typst::model::FigureElem;
use typst_html::{FrameElem, HtmlElem, attr, tag};
use typst_syntax::Span;
use typst_utils::LazyHash;

// --- [TYPES] ---------------------------------------------------------------------------

#[elem(Construct)]
struct IllustrationElem {
    #[required]
    #[internal]
    frame: LazyHash<Frame>,
}

impl Construct for IllustrationElem {
    fn construct(_: &mut Engine<'_>, args: &mut Args) -> SourceResult<Content> { bail!(args.span, "an illustration needs a laid-out frame") }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn embed(frame: Frame, alt: impl Into<EcoString>) -> Content {
    let illustration = Packed::new(IllustrationElem::new(LazyHash::new(frame)));
    let block = BlockElem::single_layouter(illustration, |illustration, _, _, _, _| Ok((*illustration.frame).clone())).pack();
    let mut args = Args::new(Span::detached(), [Value::Content(block), Value::Str(alt.into().into())]);
    ContextElem::new(figure::func().with(&mut args)).pack()
}

#[func(contextual)]
fn figure(context: Tracked<'_, Context<'_>>, body: Content, alt: EcoString) -> HintedStrResult<Content> {
    Ok(match context.styles()?.get(TargetElem::target) {
        Target::Html => HtmlElem::new(tag::div).with_attr(attr::role, "img").with_attr(attr::aria_label, alt).with_body(Some(FrameElem::new(body).pack())).pack(),
        Target::Paged | Target::Bundle => FigureElem::new(body).with_alt(Some(alt)).with_numbering(None).pack(),
    })
}
