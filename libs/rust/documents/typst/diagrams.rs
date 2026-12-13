use core::iter;
use core::ops::DerefMut;
use std::collections::HashMap;
use std::error::Report;

use itertools::Itertools as _;
use merman::svg::export::{NativeFontContext, NativeFontLimits};
use merman::{OperationControl, RenderError, RenderEvidence, RenderOutput, RenderRequest, Renderer, SvgOutput, SvgRequest};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rayon::iter::{Either, IntoParallelIterator, ParallelIterator, walk_tree_prefix};
use typst::diag::Warned;
use typst::foundations::{Bytes, Output, Repr as _};
use typst::syntax::ast::{Raw, Text};
use typst::syntax::{FileId, RootedPath, Source, SyntaxNode, VirtualRoot};
use typst::utils::hash128;
use typst_kit::files::FileStore;
use typst_kit::fonts::FontStore;

use crate::{Files, Project, TypesetError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub struct Compilation<T> {
    pub output: Result<Warned<T>, TypesetError>,
    pub evidence: Vec<(FileId, RenderEvidence)>,
    pub errors: Vec<TypesetError>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn svg_request<'family, I>(fonts: &FontStore, families: I, request: SvgRequest, limits: NativeFontLimits, control: &OperationControl) -> Result<SvgRequest, TypesetError>
where I: IntoIterator<Item = &'family str> {
    let buffers = families
        .into_iter()
        .flat_map(|family| match fonts.book().select_family(&family.to_lowercase()).collect::<Vec<_>>() {
            [] => {
                tracing::warn!(family, "font family holds no face");
                Vec::new()
            }
            indices => indices,
        })
        .filter_map(|index| fonts.font(index).ok_or(index).inspect_err(|index| tracing::warn!(index, "font index holds no readable face")).ok())
        .map(|font| font.data().clone())
        .unique()
        .map(Bytes::into_vec);
    let environment = NativeFontContext::from_font_bytes(buffers, limits, control).and_then(|context| request.environment.with_native_font_context(context)).map_err(TypesetError::NativeFont)?;
    Ok(SvgRequest { environment, pipeline: Some(request.pipeline.unwrap_or_default().into_resvg_safe()), ..request })
}

#[must_use]
pub fn blocks(source: &Source) -> Vec<(FileId, String)> {
    walk_tree_prefix(source.root(), |node| node.children())
        .filter_map(SyntaxNode::cast::<Raw<'_>>)
        .filter(|raw| raw.lang().is_some_and(|lang| lang.get() == "mermaid"))
        .map(|raw| block(source, raw.lines().map(Text::get).join("\n")))
        .collect()
}

fn block(source: &Source, text: String) -> (FileId, String) { (RootedPath::new(VirtualRoot::Project, source.id().vpath().with_extension(&format!("{:032x}.svg", hash128(&text)))).intern(), text) }

#[must_use]
pub fn svg<D, S>(renderer: &Renderer, request: &SvgRequest, control: &OperationControl, sources: D) -> impl ParallelIterator<Item = (FileId, Result<SvgOutput, RenderError>)>
where
    D: IntoParallelIterator<Item = (FileId, S)>,
    S: AsRef<str>,
{
    sources.into_par_iter().map(move |(id, source)| {
        let outcome = renderer.render(RenderRequest::svg(source.as_ref(), control.child(), request.clone())).and_then(|output| match output {
            RenderOutput::Svg(output) => output.ok_or(RenderError::NoDiagram),
            _ => Err(RenderError::UnsupportedTarget("svg")),
        });
        (id, outcome)
    })
}

pub fn compile<T, F>(project: &mut Project<F>, renderer: &Renderer, request: &SvgRequest, control: &OperationControl) -> Compilation<T>
where
    T: Output,
    F: DerefMut<Target = FileStore<Files>> + Send + Sync,
{
    struct Round {
        current: HashMap<FileId, String>,
        evidence: Vec<(FileId, RenderEvidence)>,
        failures: HashMap<FileId, RenderError>,
    }
    fn accessed<F>(files: &mut F, main: FileId) -> Vec<FileId>
    where F: DerefMut<Target = FileStore<Files>> {
        files.dependencies().1.filter(|id| *id != main).chain(iter::once(main)).collect()
    }
    fn present<F>(files: &F, main: FileId, sources: Vec<FileId>) -> HashMap<FileId, String>
    where F: DerefMut<Target = FileStore<Files>> {
        let read = |id: FileId| files.source(id).inspect_err(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), file = id.vpath().get_without_slash(), "diagram source refused")).ok();
        sources
            .into_iter()
            .flat_map(|id| match id.vpath().extension() {
                Some("mmd") => read(id).map_or_default(|source| vec![block(&source, source.text().to_owned())]),
                extension if id == main || extension == Some("typ") => read(id).map_or_default(|source| blocks(&source)),
                _ => Vec::new(),
            })
            .collect()
    }
    fn round<T, F>(project: &mut Project<F>, renderer: &Renderer, request: &SvgRequest, control: &OperationControl, module: FileId, Round { current, evidence, failures }: Round) -> Compilation<T>
    where
        T: Output,
        F: DerefMut<Target = FileStore<Files>> + Send + Sync,
    {
        let settled = |files: &Files, failures: &HashMap<FileId, RenderError>, id: FileId| files.diagrams.contains_key(&id) || failures.contains_key(&id);
        let pending = current.iter().filter(|&(&id, _)| !settled(project.files.loader(), &failures, id)).map(|(&id, text)| (id, text.as_str())).collect::<Vec<_>>();
        let ((images, reports), refused): ((Vec<_>, Vec<_>), Vec<_>) = svg(renderer, request, control, pending).partition_map(|(id, result)| match result.map(SvgOutput::into_parts) {
            Ok((svg, report)) => Either::Left(((id, Bytes::from_string(svg)), (id, report))),
            Err(source) => Either::Right((id, source)),
        });
        let evidence = iter::chain(evidence, reports).collect::<Vec<_>>();
        let failures = iter::chain(failures, refused).collect::<HashMap<_, _>>();
        let files = project.files.loader_mut();
        files.diagrams.extend(images);
        files.diagrams.retain(|id, _| current.contains_key(id));
        let table = current
            .iter()
            .filter(|&(id, _)| files.diagrams.contains_key(id))
            .sorted_unstable_by_key(|(id, text)| (*text, id.vpath().get_with_slash()))
            .format_with("", |(id, text), row| row(&format_args!("({}, {}),", text.repr(), id.vpath().get_with_slash().repr())));
        let text = format!(
            "#let diagrams = ({table}).to-dict()\n\
             #let mermaid(body, ..options) = {{\n  \
             show raw.where(lang: \"mermaid\"): it => if it.text in diagrams {{ image(diagrams.at(it.text), alt: it.text, ..options) }} else {{ it }}\n  \
             body\n\
             }}\n"
        );
        files.diagrams.insert(module, Bytes::from_string(text));
        project.files.reset();
        let output = crate::compile::<T>(&*project);
        let main = project.main;
        let current = present(&project.files, main, accessed(&mut project.files, main));
        let unsettled = current.keys().copied().find(|&id| !settled(project.files.loader(), &failures, id));
        match unsettled {
            None => Compilation { output, evidence, errors: failures.into_iter().map(|(id, source)| TypesetError::Diagram { path: id.vpath().clone(), source: Box::new(source) }).collect() },
            Some(_) => become round(project, renderer, request, control, module, Round { current, evidence, failures }),
        }
    }
    let main = project.main;
    let module = RootedPath::new(VirtualRoot::Project, main.vpath().with_extension("mermaid.typ")).intern();
    let sources = accessed(&mut project.files, main);
    project.files.reset();
    let current = present(&project.files, main, sources);
    project.files.loader_mut().diagrams.clear();
    round(project, renderer, request, control, module, Round { current, evidence: Vec::new(), failures: HashMap::new() })
}
