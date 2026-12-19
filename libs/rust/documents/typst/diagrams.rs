use core::ops::{ControlFlow, DerefMut};
use std::collections::{BTreeSet, HashSet};
use std::error::Report;

use itertools::Itertools as _;
use merman::{RenderError, RenderEvidence, RenderOutput, RenderRequest, Renderer, SvgOutput, SvgRequest};
use merman_export::{NativeFontContext, NativeFontLimits};
use merman_model::OperationControl;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rayon::iter::{IntoParallelIterator, ParallelIterator, walk_tree_prefix};
use typst::diag::{FileError, Warned};
use typst::foundations::{Bytes, Output, Repr as _};
use typst::syntax::ast::{Raw, Text};
use typst::syntax::{FileId, RootedPath, Source, SyntaxNode, VirtualRoot};
use typst::utils::hash128;
use typst_kit::files::FileStore;
use typst_kit::fonts::FontStore;

use crate::files::Files;
use crate::{Project, TypstError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub struct Compilation<T> {
    pub output: Result<Warned<T>, TypstError>,
    pub evidence: Vec<(FileId, RenderEvidence)>,
    pub errors: Vec<TypstError>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn svg_request<'family, I>(fonts: &FontStore, families: I, request: SvgRequest, limits: NativeFontLimits, control: &OperationControl) -> Result<SvgRequest, TypstError>
where I: IntoIterator<Item = &'family str> {
    let buffers = families
        .into_iter()
        .flat_map(|family| {
            let mut indices = fonts.book().select_family(&family.to_lowercase()).peekable();
            indices.peek().is_none().then(|| tracing::warn!(family, "font family holds no face"));
            indices
        })
        .filter_map(|index| fonts.font(index).ok_or(index).inspect_err(|index| tracing::warn!(index, "font index holds no readable face")).ok())
        .map(|font| font.data().clone())
        .unique()
        .map(Bytes::into_vec);
    let environment = NativeFontContext::from_font_bytes(buffers, limits, control).and_then(|context| request.environment.with_native_font_context(context)).map_err(TypstError::NativeFont)?;
    Ok(SvgRequest { environment, pipeline: Some(request.pipeline.unwrap_or_default().into_resvg_safe()), ..request })
}

#[must_use]
pub fn blocks(source: &Source) -> Vec<(FileId, String)> {
    walk_tree_prefix(source.root(), |node| node.children())
        .filter_map(SyntaxNode::cast::<Raw<'_>>)
        .filter(|raw| raw.lang().is_some_and(|lang| lang.get() == "mermaid"))
        .map(|raw| block(source.id(), raw.lines().map(Text::get).join("\n")))
        .collect()
}

#[must_use]
pub fn svg<D, S>(renderer: &Renderer, request: &SvgRequest, control: &OperationControl, sources: D) -> impl ParallelIterator<Item = (FileId, Result<SvgOutput, RenderError>)>
where
    D: IntoParallelIterator<Item = (FileId, S)>,
    S: AsRef<str>,
{
    sources.into_par_iter().map(move |(id, source)| (id, render(renderer, request, control, source.as_ref())))
}

pub fn compile<T, F>(project: &mut Project<F>, renderer: &Renderer, request: &SvgRequest, control: &OperationControl) -> Compilation<T>
where
    T: Output,
    F: DerefMut<Target = FileStore<Files>> + Send + Sync,
{
    fn resolve<T>(pass: &mut impl FnMut(T) -> ControlFlow<T, T>, previous: T) -> T {
        match pass(previous) {
            ControlFlow::Break(output) => output,
            ControlFlow::Continue(output) => become resolve(pass, output),
        }
    }
    let module = RootedPath::new(VirtualRoot::Project, project.main.vpath().with_extension("mermaid.typ")).intern();
    let compile = |world: &mut Project<F>, rows: &BTreeSet<(String, &str)>| {
        let table = rows.iter().format_with("", |(text, path), row| row(&format_args!("({}, {}),", text.repr(), path.repr())));
        let text = format!(
            "#let diagrams = ({table}).to-dict()\n\
             #let mermaid(body, ..options) = {{\n  \
             show raw.where(lang: \"mermaid\"): it => if it.text in diagrams {{ image(diagrams.at(it.text), alt: it.text, ..options) }} else {{ it }}\n  \
             body\n\
             }}\n"
        );
        world.files.loader_mut().diagrams.insert(module, Bytes::from_string(text));
        world.files.reset();
        crate::compilation::compile::<T>(&*world)
    };
    let mut visited = HashSet::from([module]);
    project.files.loader_mut().diagrams.clear();
    let mut settled = HashSet::new();
    let mut rows = BTreeSet::new();
    let mut evidence = Vec::new();
    let mut errors = Vec::new();
    let initial = compile(project, &rows);
    let output = resolve(
        &mut |previous| {
            let sources = project.files.dependencies().1.filter(|&id| visited.insert(id)).collect::<Vec<_>>();
            let pending = sources.into_iter().flat_map(|id| present(&project.files, project.main, id)).filter(|(id, _)| settled.insert(*id)).collect::<Vec<_>>();
            let diagrams = &mut project.files.loader_mut().diagrams;
            let before = rows.len();
            pending.into_par_iter().map(|(id, text)| (id, render(renderer, request, control, &text).map(SvgOutput::into_parts), text)).collect::<Vec<_>>().into_iter().for_each(
                |(id, outcome, text)| match outcome {
                    Ok((svg, report)) => {
                        diagrams.insert(id, Bytes::from_string(svg));
                        rows.insert((text, id.get().vpath().get_with_slash()));
                        evidence.push((id, report));
                    }
                    Err(source) => errors.push(TypstError::Diagram { path: id.vpath().clone(), source: Box::new(source) }),
                },
            );
            (before != rows.len()).then(|| compile(project, &rows)).map_or(ControlFlow::Break(previous), ControlFlow::Continue)
        },
        initial,
    );
    Compilation { output, evidence, errors }
}

fn block(source: FileId, text: String) -> (FileId, String) { (RootedPath::new(VirtualRoot::Project, source.vpath().with_extension(&format!("{:032x}.svg", hash128(&text)))).intern(), text) }

fn present(files: &FileStore<Files>, main: FileId, id: FileId) -> Vec<(FileId, String)> {
    let refused = |error: &FileError| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), file = id.vpath().get_without_slash(), "diagram source refused");
    match id.vpath().extension() {
        Some("mmd") => files.file(id).and_then(|bytes| bytes.as_str().map(str::to_owned).map_err(FileError::from)).inspect_err(refused).map_or_default(|text| vec![block(id, text)]),
        extension if id == main || extension == Some("typ") => files.source(id).inspect_err(refused).map_or_default(|source| blocks(&source)),
        _ => Vec::new(),
    }
}

fn render(renderer: &Renderer, request: &SvgRequest, control: &OperationControl, source: &str) -> Result<SvgOutput, RenderError> {
    let source = source.strip_prefix('\u{feff}').unwrap_or(source);
    renderer.render(RenderRequest::svg(source, control.child(), request.clone())).and_then(|output| match output {
        RenderOutput::Svg(output) => output.ok_or(RenderError::NoDiagram),
        _ => Err(RenderError::UnsupportedTarget("svg")),
    })
}
