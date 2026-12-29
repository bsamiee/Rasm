use std::sync::nonpoison::RwLock;
use std::sync::{Arc, OnceLock};

use itertools::Itertools as _;
use merman::model::runtime::RuntimeValueSource;
use merman::svg::export::{NativeFontContext, NativeFontLimits};
use merman::{DiagramFamilyId, OperationControl, RenderError, Renderer, SvgOutput, SvgRequest};
use rustc_hash::FxHashMap;
use typst::foundations::{Bytes, Output, Str};
use typst::syntax::FileId;
use typst_kit::fonts::FontStore;

use self::image::SankeyLabels;
use self::show::Session;
use self::source::{diagnostic, identify};
use crate::files::{Storage, without_bom};
use crate::{Document, Project, TypstError};

// --- [MODULES] -------------------------------------------------------------------------

pub mod flows;
mod image;
mod show;
mod source;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Eq, PartialEq, Hash)]
pub struct BlockId {
    pub file: FileId,
    pub index: usize,
}

#[derive(Debug, Clone)]
pub struct Diagram {
    pub svg: Arc<SvgOutput>,
    pub image: typst::visualize::ImageElem,
}

#[derive(Debug)]
pub struct Compilation<T> {
    pub output: Result<Document<T>, TypstError>,
    pub evidence: Vec<(BlockId, Arc<SvgOutput>)>,
    pub errors: Vec<TypstError>,
}

#[derive(Debug)]
pub struct Compiler {
    renderer: Renderer,
    request: SvgRequest,
    cache: RwLock<FxHashMap<Str, Arc<OnceLock<Diagram>>>>,
}

impl Default for Compiler {
    fn default() -> Self {
        let renderer = Renderer::new();
        let request = renderer.default_svg_request();
        Self::new(renderer, request)
    }
}

impl Clone for Compiler {
    fn clone(&self) -> Self { Self { renderer: self.renderer.clone(), request: self.request.clone(), cache: RwLock::new(self.cache.read().clone()) } }
}

impl Compiler {
    #[must_use]
    pub fn new(renderer: Renderer, mut request: SvgRequest) -> Self {
        let pipeline = request.pipeline.take().unwrap_or_default().into_resvg_safe().with_family_postprocessor(DiagramFamilyId::SANKEY, SankeyLabels);
        Self { renderer, request: request.with_pipeline(pipeline), cache: RwLock::default() }
    }

    pub fn render(&self, source: &str, control: &OperationControl) -> Result<Diagram, Arc<RenderError>> {
        let source = without_bom(source);
        let render = || {
            let svg = self.renderer.render_svg_with(source, self.request.clone(), control.child())?;
            Diagram::new(svg, source, control).map_err(RenderError::from).map_err(Arc::new)
        };
        match control.input_resource_policy() {
            Some(_) => render(),
            None => {
                control.checkpoint().map_err(RenderError::from)?;
                let existing = self.cache.read().get(source).cloned();
                let slot = existing.unwrap_or_else(|| self.cache.write().entry(Str::from(source)).or_default().clone());
                let outcome = match slot.get_or_try_init(|| {
                    let diagram = render().map_err(Err)?;
                    let context = diagram.svg.evidence().operation_context();
                    match (context.clock_source(), context.random_source()) {
                        (RuntimeValueSource::System, _) | (_, RuntimeValueSource::System) => Err(Ok(Box::new(diagram))),
                        _ => Ok(diagram),
                    }
                }) {
                    Ok(diagram) => Ok(diagram.clone()),
                    Err(uncached) => {
                        let mut cache = self.cache.write();
                        (Arc::strong_count(&slot) == 2).then(|| cache.remove(source));
                        uncached.map(|diagram| *diagram)
                    }
                };
                control.checkpoint().map_err(RenderError::from)?;
                outcome
            }
        }
    }

    #[must_use]
    pub fn compile<T>(&mut self, project: &Project<impl Storage>, control: &OperationControl) -> Compilation<T>
    where T: Output {
        let session = Session::new(self.clone(), control.clone());
        let mut current = project.borrowed();
        session.install(&mut current);
        let (observed, output) = current.observed::<T>();
        let placed = match &output {
            Ok(compiled) => source::placements(compiled.output.introspector()),
            Err(_) => session.attempts(),
        };
        let (evidence, failures): (Vec<_>, Vec<_>) = identify(&observed, placed)
            .filter_map(|(block, origin)| session.outcome(&origin.text).map(|outcome| outcome.map(|diagram| (block, diagram.svg)).map_err(|error| (block, origin, error))))
            .partition_result();
        let output = output.map(|mut compiled| {
            compiled.warnings.extend(failures.iter().map(|(_, origin, error)| diagnostic(&observed, origin, error)));
            compiled
        });
        let errors = failures.into_iter().map(|(block, _, source)| TypstError::Diagram { block, source }).collect();
        self.cache = RwLock::new(session.retain());
        Compilation { output: Document::new(project.with_storage(observed.files), output), evidence, errors }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn blocks(source: &typst::syntax::Source) -> impl ExactSizeIterator<Item = (BlockId, Str)> + use<> {
    let file = source.id();
    source::raws(source)
        .enumerate()
        .map(|(index, raw)| {
            let text = raw.lines().map(typst::syntax::ast::Text::get).join("\n");
            (BlockId { file, index }, Str::from(text))
        })
        .collect::<Vec<_>>()
        .into_iter()
}

pub fn svg_request<'family>(
    fonts: &FontStore,
    families: impl IntoIterator<Item = &'family str>,
    request: SvgRequest,
    limits: NativeFontLimits,
    control: &OperationControl,
) -> Result<SvgRequest, TypstError> {
    let buffers = families
        .into_iter()
        .flat_map(|family| {
            let mut indices = fonts.book().select_family(&family.to_lowercase()).peekable();
            indices.peek().is_none().then(|| tracing::warn!(family, "font family holds no face"));
            indices
        })
        .unique()
        .filter_map(|index| fonts.font(index).ok_or(index).inspect_err(|index| tracing::warn!(index, "font index holds no readable face")).ok())
        .map(|font| font.data().clone())
        .unique()
        .map(Bytes::into_vec);
    let environment = NativeFontContext::from_font_bytes(buffers, limits, control).and_then(|context| request.environment.with_native_font_context(context))?;
    Ok(SvgRequest { environment, ..request })
}
