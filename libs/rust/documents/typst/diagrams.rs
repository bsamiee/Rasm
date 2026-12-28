use std::sync::Arc;

use itertools::Itertools as _;
use merman::{RenderError, Renderer, SvgOutput, SvgRequest};
use merman::svg::export::{NativeFontContext, NativeFontLimits};
use merman::model::OperationControl;
use rayon::iter::{IntoParallelIterator, ParallelIterator};
use rustc_hash::{FxHashMap, FxHashSet};
use typst::diag::{At as _, FileResult, SourceDiagnostic, Warned};
use typst::foundations::{Args, Bytes, Dict, Func, IntoValue as _, Output, Str};
use typst::introspection::MAX_ITERS;
use typst::syntax::{FileId, Source, Span};
use typst_kit::diagnostics::DiagnosticWorld as _;
use typst_kit::fonts::FontStore;

use crate::compilation::evaluate;
use crate::diagnostics::typst_error;
use crate::files::Storage;
use crate::{Document, Project, Sources, TypstError};
use self::image::Image;
use self::source::{Snippet, SourceBlocks, SourceFormat, computed, diagnostic, observed, placements, read, snippets};

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod geometry;
mod image;
mod source;

// --- [VALUES] --------------------------------------------------------------------------

const MERMAID: &str = "mermaid";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Eq, PartialEq, Hash)]
pub struct BlockId {
    pub file: FileId,
    pub index: usize,
}

#[derive(Debug)]
pub struct Compilation<T> {
    pub output: Result<Document<T>, TypstError>,
    pub evidence: Vec<(BlockId, Arc<SvgOutput>)>,
    pub errors: Vec<TypstError>,
}

#[derive(Debug, Clone)]
pub struct Compiler {
    renderer: Renderer,
    request: SvgRequest,
    previous: Arc<FxHashMap<Str, Image>>,
}

#[derive(Default)]
struct Renderings {
    sources: FxHashMap<(FileId, SourceFormat), FileResult<Arc<[Snippet]>>>,
    assets: Dict,
    outcomes: FxHashMap<Str, Result<Image, Arc<RenderError>>>,
}

impl Renderings {
    fn discover(&mut self, world: &Project<Sources>) -> Vec<SourceBlocks> {
        observed(world)
            .map(|key @ (file, format)| SourceBlocks {
                file,
                format,
                snippets: self.sources.entry(key).or_insert_with(|| read(world, file, format)).clone(),
            })
            .collect()
    }

    fn render(&mut self, compiler: &Compiler, control: &OperationControl, pending: &[&Str]) -> bool {
        let rendered = pending.into_par_iter().map(|&text| {
            let outcome = match compiler.previous.get(text) {
                Some(svg) if control.input_resource_policy().is_none() => control.checkpoint().map(|()| svg.clone()).map_err(RenderError::from),
                _ => compiler.renderer.render_svg_with(mermaid_source(text), compiler.request.clone(), control.child()).map(|svg| Image::new(svg, text, control)),
            };
            (text.clone(), outcome.map_err(Arc::new))
        }).collect::<Vec<_>>();
        let previous = self.assets.len();
        self.assets.extend(rendered.iter().filter_map(|(text, outcome)| {
            Some((text.clone(), outcome.as_ref().ok()?.value.clone()))
        }));
        self.outcomes.extend(rendered);
        self.assets.len() > previous
    }

    fn finish<T: Output>(
        &self,
        world: Project<Sources>,
        output: Result<Warned<T>, TypstError>,
        authored: &[SourceBlocks],
        placed: &[Snippet],
    ) -> Compilation<T> {
        let visible = placed.iter().flat_map(|snippet| [(snippet.span, &snippet.text), (Span::detached(), &snippet.text)]).collect::<FxHashSet<_>>();
        let ordered = authored.iter().sorted_by_cached_key(|source| (world.name(source.file), source.file.into_raw()));
        let declared = ordered.as_slice().iter().flat_map(|&source| {
            source.snippets().iter().enumerate().map(move |(index, snippet)| (BlockId { file: source.file, index }, source.format, snippet))
        });
        let (evidence, failed): (Vec<_>, Vec<_>) = declared
            .filter(|(_, _, snippet)| output.is_err() || visible.contains(&(snippet.span, &snippet.text)))
            .chain(computed(world.main, placed, authored))
            .filter_map(|(block, format, snippet)| {
                self.outcomes.get(&snippet.text).map(|result| match result {
                    Ok(image) => Ok((block, image.output.clone())),
                    Err(source) => Err((block, format, snippet, source)),
                })
            })
            .partition_result();
        let output = Document::new(world, output.map(|mut compiled| {
            compiled.warnings.extend(failed.iter().map(|&(block, format, snippet, source)| diagnostic(block.file, format, snippet, source)));
            compiled
        }));
        let errors = ordered.into_iter()
            .filter_map(|blocks| blocks.snippets.as_ref().err().map(|source| TypstError::DiagramSource { file: blocks.file, source: source.clone() }))
            .chain(failed.into_iter().map(|(block, _, _, source)| TypstError::Diagram { block, source: source.clone() }))
            .collect();
        Compilation { output, evidence, errors }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOURCES]

pub fn blocks(source: &Source) -> impl ExactSizeIterator<Item = (BlockId, Str)> + use<> {
    let file = source.id();
    snippets(source).into_iter().enumerate().map(move |(index, snippet)| (BlockId { file, index }, snippet.text))
}

// --- [RENDERING]

pub fn svg_request<'family, I>(fonts: &FontStore, families: I, request: SvgRequest, limits: NativeFontLimits, control: &OperationControl) -> Result<SvgRequest, TypstError>
where I: IntoIterator<Item = &'family str> {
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

#[must_use]
pub fn svg<D, K, S>(
    renderer: &Renderer,
    request: &SvgRequest,
    control: &OperationControl,
    sources: D,
) -> impl ParallelIterator<Item = (K, Result<SvgOutput, RenderError>)>
where
    D: IntoParallelIterator<Item = (K, S)>,
    K: Send,
    S: AsRef<str>,
{
    sources.into_par_iter().map(move |(id, source)| {
        (id, renderer.render_svg_with(mermaid_source(source.as_ref()), request.clone(), control.child()))
    })
}

fn mermaid_source(text: &str) -> &str { text.strip_prefix(crate::project::sources::UTF8_BOM).unwrap_or(text) }

// --- [COMPILATION] ---------------------------------------------------------------------

impl Default for Compiler {
    fn default() -> Self {
        let renderer = Renderer::new();
        let request = renderer.default_svg_request();
        Self::new(renderer, request)
    }
}

impl Compiler {
    #[must_use]
    pub fn new(renderer: Renderer, mut request: SvgRequest) -> Self {
        let pipeline = request.pipeline.take().unwrap_or_default().into_resvg_safe();
        Self { renderer, request: request.with_pipeline(pipeline), previous: Arc::default() }
    }

    #[must_use]
    pub fn compile<T: Output>(&mut self, project: &Project<impl Storage>, control: &OperationControl) -> Compilation<T> {
        let show = evaluate(project, include_str!("diagrams/render.typ"))
            .and_then(|value| value.output.cast::<Func>().at(Span::detached()).map_err(|diagnostics| typst_error(project, &diagnostics)));
        let show = match show {
            Ok(show) => show,
            Err(error) => return Compilation { output: Err(error), evidence: Vec::new(), errors: Vec::new() },
        };
        let mut current = project.borrowed();
        let mut rendering = Renderings::default();
        let mut iterations = 0..MAX_ITERS;
        let result = loop {
            let mut args = Args::new(Span::detached(), [MERMAID.into_value(), rendering.assets.clone().into_value()]);
            current.set_system(MERMAID, show.clone().with(&mut args));
            let (world, output) = current.observed::<T>();
            let placed = output.as_ref().ok().into_iter().flat_map(|compiled| placements(compiled.output.introspector())).collect::<Vec<_>>();
            let authored = rendering.discover(&world);
            let pending = authored.iter().flat_map(SourceBlocks::snippets).chain(&placed)
                .map(|snippet| &snippet.text)
                .filter(|&text| !rendering.outcomes.contains_key(text))
                .unique()
                .collect::<Vec<_>>();
            let output = match (pending.as_slice(), iterations.next()) {
                (pending @ [_, ..], Some(_)) if rendering.render(self, control, pending) => continue,
                ([_, ..], None) => output.map(|mut compiled| {
                    compiled.warnings.push(SourceDiagnostic::warning(Span::detached(), "Mermaid diagrams did not settle after layout changes"));
                    compiled
                }),
                _ => output,
            };
            break rendering.finish(world, output, &authored, &placed);
        };
        self.previous = match control.input_resource_policy() {
            None => Arc::new(rendering.outcomes.into_iter().filter_map(|(text, outcome)| Some((text, outcome.ok().filter(Image::reusable)?))).collect()),
            Some(_) => Arc::default(),
        };
        result
    }
}
