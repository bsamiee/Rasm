use core::ops::{ControlFlow, DerefMut};
use std::collections::{BTreeMap, HashSet};

use itertools::Itertools as _;
use merman::{RenderError, RenderEvidence, Renderer, SvgOutput, SvgRequest};
use merman_export::{NativeFontContext, NativeFontLimits};
use merman_model::OperationControl;
use rayon::iter::{IntoParallelIterator, ParallelIterator, walk_tree_prefix};
use typst::diag::{FileError, Warned};
use typst::foundations::{Bytes, Output, Repr as _};
use typst::syntax::ast::{Raw, Text};
use typst::syntax::{FileId, RootedPath, Source, SyntaxNode, VirtualRoot};
use typst::utils::hash128;
use typst_kit::diagnostics::DiagnosticWorld as _;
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
        .unique()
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
    fn resolve<T>(pass: &mut impl FnMut() -> ControlFlow<T>) -> T {
        match pass() {
            ControlFlow::Break(output) => output,
            ControlFlow::Continue(()) => become resolve(pass),
        }
    }
    let module = project.main.get().map(|path| path.with_extension("mermaid.typ")).intern();
    let compile = |world: &mut Project<F>, rows: &BTreeMap<String, &str>| {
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
    let mut rows = BTreeMap::new();
    let mut evidence = Vec::new();
    let mut errors = Vec::new();
    let output = resolve(&mut || {
        let output = compile(project, &rows);
        let sources = project.files.dependencies().1.filter(|&id| visited.insert(id)).collect::<Vec<_>>();
        let pending = sources
            .into_iter()
            .sorted_by_cached_key(|&id| project.name(id))
            .flat_map(|id| match present(&project.files, project.main, id) {
                Ok(blocks) => blocks,
                Err(source) => {
                    errors.push(TypstError::DiagramSource { path: project.name(id), source });
                    Vec::new()
                }
            })
            .filter(|(id, _)| settled.insert(*id))
            .collect::<Vec<_>>();
        let diagrams = &mut project.files.loader_mut().diagrams;
        let before = diagrams.len();
        pending.into_par_iter().map(|(id, text)| (id, render(renderer, request, control, &text).map(SvgOutput::into_parts), text)).collect::<Vec<_>>().into_iter().for_each(|(id, outcome, text)| {
            match outcome {
                Ok((svg, report)) => {
                    diagrams.insert(id, Bytes::from_string(svg));
                    rows.entry(text).or_insert(id.get().vpath().get_with_slash());
                    evidence.push((id, report));
                }
                Err(source) => errors.push(TypstError::Diagram { path: id.vpath().clone(), source: Box::new(source) }),
            }
        });
        (before == diagrams.len()).then_some(output).map_or(ControlFlow::Continue(()), ControlFlow::Break)
    });
    Compilation { output, evidence, errors }
}

fn block(source: FileId, text: String) -> (FileId, String) {
    (RootedPath::new(VirtualRoot::Project, source.vpath().with_extension(&format!("{:032x}.svg", hash128(&(source.get(), &text))))).intern(), text)
}

fn present(files: &FileStore<Files>, main: FileId, id: FileId) -> Result<Vec<(FileId, String)>, FileError> {
    match id.vpath().extension() {
        Some("mmd") => files.file(id).and_then(|bytes| Ok(vec![block(id, bytes.as_str()?.to_owned())])),
        extension if id == main || extension == Some("typ") => files.source(id).map(|source| blocks(&source)),
        _ => Ok(Vec::new()),
    }
}

fn render(renderer: &Renderer, request: &SvgRequest, control: &OperationControl, source: &str) -> Result<SvgOutput, RenderError> {
    let source = source.strip_prefix('\u{feff}').unwrap_or(source);
    renderer.render_svg_with(source, request.clone(), control.child())
}
