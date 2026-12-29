use core::hash::{Hash, Hasher};
use core::iter;
use std::sync::nonpoison::{Mutex, RwLock};
use std::sync::{Arc, OnceLock};

use ecow::EcoString;
use itertools::Itertools as _;
use merman::{OperationControl, RenderError};
use rustc_hash::{FxHashMap, FxHashSet};
use typst::World as _;
use typst::comemo::Tracked;
use typst::diag::{At as _, FileError, SourceResult};
use typst::engine::Engine;
use typst::foundations::{Arg, Args, Content, Context, IntoValue as _, NativeElement as _, NativeFunc as _, Recipe, Repr, Smart, Str, StyleChain, Transformation, Value, func, ty};
use typst::layout::BoxElem;
use typst::syntax::{RootedPath, Span, Spanned};
use typst::text::{RawContent, RawElem};
use typst::visualize::{ImageElem, ImageFormat, VectorFormat};

use super::source::Origin;
use super::{Compiler, Diagram};
use crate::Project;
use crate::files::without_bom;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Run {
    compiler: Compiler,
    control: OperationControl,
    outcomes: RwLock<FxHashMap<Str, Arc<OnceLock<Result<Diagram, Arc<RenderError>>>>>>,
    requests: Mutex<FxHashSet<Origin>>,
}

#[ty]
#[derive(Debug, Clone)]
pub(super) struct Session(Arc<Run>);

impl Session {
    pub(super) fn new(compiler: Compiler, control: OperationControl) -> Self { Self(Arc::new(Run { compiler, control, outcomes: RwLock::default(), requests: Mutex::default() })) }

    pub(super) fn install<F>(&self, project: &mut Project<F>) { project.set_system(language(), mermaid::func().with(&mut Args::new(Span::detached(), [self.clone()]))); }

    fn render(&self, origin: &Origin) -> Result<Diagram, Arc<RenderError>> {
        self.0.requests.lock().insert(origin.clone());
        let source = without_bom(&origin.text);
        let existing = self.0.outcomes.read().get(source).cloned();
        let slot = existing.unwrap_or_else(|| self.0.outcomes.write().entry(source.into()).or_default().clone());
        slot.get_or_init(|| self.0.compiler.render(&origin.text, &self.0.control)).clone()
    }

    pub(super) fn outcome(&self, text: &Str) -> Option<Result<Diagram, Arc<RenderError>>> { self.0.outcomes.read().get(without_bom(text))?.get().cloned() }

    pub(super) fn attempts(&self) -> Vec<Origin> {
        self.0.requests.lock().iter().sorted_unstable_by(|first, second| (first.span.into_raw(), &first.text).cmp(&(second.span.into_raw(), &second.text))).cloned().collect()
    }

    pub(super) fn retain(&self) -> FxHashMap<Str, Arc<OnceLock<Diagram>>> {
        let outcomes = core::mem::take(&mut *self.0.outcomes.write());
        self.0.requests.lock().clear();
        let reusable = self.0.control.input_resource_policy().is_none();
        let mut cached = core::mem::take(&mut *self.0.compiler.cache.write());
        cached.retain(|text, slot| reusable && slot.get().is_some() && outcomes.get(text).and_then(|outcome| outcome.get()).is_some_and(Result::is_ok));
        cached
    }
}

impl PartialEq for Session {
    fn eq(&self, other: &Self) -> bool { Arc::ptr_eq(&self.0, &other.0) }
}

impl Hash for Session {
    fn hash<H>(&self, state: &mut H)
    where H: Hasher {
        Arc::as_ptr(&self.0).hash(state);
    }
}

impl Repr for Session {
    fn repr(&self) -> EcoString { language().into() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn language() -> &'static str { mermaid::data().name }

#[func]
fn mermaid(engine: &mut Engine<'_>, context: Tracked<'_, Context<'_>>, args: &mut Args, session: Session, input: Spanned<Value>) -> SourceResult<Content> {
    match input.v {
        Value::Content(body) => {
            let styles = context.styles().unwrap_or_default();
            let raw = body.to_packed::<RawElem>().filter(|raw| raw.lang.get_ref(styles).as_deref() == Some(language()));
            match raw {
                Some(raw) => paint(
                    engine,
                    args,
                    &session,
                    Origin { text: raw.text.clone().into_value().cast::<Str>().at(input.span)?, span: Span::find([raw.span(), input.span]), file: None },
                    raw.block.get(styles),
                    Some(body),
                ),
                None => {
                    let selector = RawElem::ELEM.where_(iter::once((RawElem::lang.index(), language().into_value())).collect());
                    let mut options = args.take();
                    options.insert(0, Span::detached(), session.into_value());
                    Ok(body.styled(Recipe::new(Some(selector), Transformation::Func(mermaid::func().with(&mut options)), args.span)))
                }
            }
        }
        source => {
            let (text, file) = match source {
                Value::Str(text) => (text, None),
                Value::Bytes(bytes) => (bytes.to_str().map_err(FileError::from).at(input.span)?, None),
                value => {
                    let kind = value.ty();
                    let file = value.cast::<RootedPath>().map_err(|_| ecow::eco_format!("expected content, Mermaid text, UTF-8 bytes, or a path, found {kind}")).at(input.span)?.intern();
                    (engine.world.file(file).at(input.span)?.to_str().map_err(FileError::from).at(input.span)?, Some(file))
                }
            };
            paint(engine, args, &session, Origin { text, span: input.span, file }, true, None)
        }
    }
}

fn paint(engine: &mut Engine<'_>, args: &mut Args, session: &Session, origin: Origin, block: bool, original: Option<Content>) -> SourceResult<Content> {
    let block = args.named("block")?.unwrap_or(block);
    let fallback = args.named::<Smart<Value>>("fallback")?.unwrap_or_default().map(Value::display);
    let alt = args.named::<Smart<Option<EcoString>>>("alt")?.unwrap_or_default();
    let body = match session.render(&origin) {
        Ok(diagram) => {
            let mut options = args.take();
            let span = origin.span;
            let image = match options.items.as_slice() {
                [] => match alt {
                    Smart::Auto => diagram.image.pack(),
                    Smart::Custom(alt) => diagram.image.with_alt(alt).pack(),
                },
                _ => {
                    let alt = alt.unwrap_or_else(|| diagram.image.alt.get_cloned(StyleChain::default()));
                    options.push(span, diagram.image.source.derived.data.into_value());
                    options.items.extend([Arg { span, name: Some("alt".into()), value: Spanned::new(alt.into_value(), span) }, Arg {
                        span,
                        name: Some("format".into()),
                        value: Spanned::new(ImageFormat::Vector(VectorFormat::Svg).into_value(), span),
                    }]);
                    let image = ImageElem::ELEM.construct(engine, &mut options)?;
                    options.finish()?;
                    image
                }
            };
            match (!block).then(BoxElem::new) {
                None => image,
                Some(container) => container.with_body(Some(image)).pack(),
            }
        }
        Err(_) => {
            args.items.clear();
            fallback.unwrap_or_else(|| original.unwrap_or_else(|| RawElem::new(RawContent::Text(origin.text.clone().into())).with_block(block).pack()))
        }
    };
    let span = origin.span;
    Ok(origin.marker() + body.spanned(span))
}
