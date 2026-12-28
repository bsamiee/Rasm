use std::borrow::Cow;
use std::error::Report;
use std::sync::Arc;

use ecow::EcoString;
use merman::svg::{RenderResult, SvgPostprocessContext, SvgPostprocessor};
use merman::{OperationControl, OperationControlResult, SvgOutput};
use merman_core_preprocess::frontmatter::decode_frontmatter_controlled;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use roxmltree::Document;
use serde::Deserialize;
use typst::foundations::{Bytes, Derived, Smart};
use typst::loading::{DataSource, LoadSource, Loaded};
use typst::syntax::{Span, Spanned};
use typst::visualize::{ImageElem, ImageFormat, VectorFormat};

use super::Diagram;

// --- [TYPES] ---------------------------------------------------------------------------

struct Svg(Arc<SvgOutput>);

impl AsRef<str> for Svg {
    fn as_ref(&self) -> &str { self.0.svg() }
}

pub(super) struct SankeyLabels;

impl SvgPostprocessor for SankeyLabels {
    fn name(&self) -> &'static str { "sankey-label-lines" }

    fn process<'svg>(&self, svg: Cow<'svg, str>, _: &SvgPostprocessContext<'_>) -> RenderResult<Cow<'svg, str>> {
        let amended = parse(&svg).and_then(|tree| {
            let mut labels = tree
                .descendants()
                .filter(|node| node.has_tag_name("text"))
                .filter_map(|label| {
                    let x = svg.get(label.attribute_node("x")?.range_value())?;
                    let text = label.first_child().filter(|node| node.is_text() && node.next_sibling().is_none())?.range();
                    let (name, value) = svg.get(text.clone())?.split_once('\n')?;
                    Some((text, format!(r#"<tspan x="{x}" dy="-0.25em">{name}</tspan><tspan x="{x}" dy="1em">{value}</tspan>"#)))
                })
                .peekable();
            labels.peek()?;
            labels
                .chain([(svg.len()..svg.len(), String::new())])
                .scan(0, |end, (range, replacement)| {
                    let start = core::mem::replace(end, range.end);
                    Some([svg.get(start..range.start).map(Cow::Borrowed), Some(Cow::Owned(replacement))])
                })
                .flatten()
                .collect::<Option<String>>()
        });
        Ok(amended.map_or(svg, Cow::Owned))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Diagram {
    pub(super) fn new(svg: SvgOutput, source: &str, control: &OperationControl) -> OperationControlResult<Self> {
        let svg = Arc::new(svg);
        let data = Bytes::from_string(Svg(svg.clone()));
        let image = ImageElem::new(Derived::new(DataSource::Bytes(data.clone()), Loaded::new(Spanned::new(LoadSource::Bytes, Span::detached()), data)))
            .with_format(Smart::Custom(ImageFormat::Vector(VectorFormat::Svg)))
            .with_alt(Some(description(svg.svg(), source, control)?));
        Ok(Self { svg, image })
    }
}

fn description(svg: &str, source: &str, control: &OperationControl) -> OperationControlResult<EcoString> {
    #[derive(Deserialize)]
    struct Metadata {
        description: Option<String>,
    }
    let description = (svg.contains("<desc") || svg.contains("<title")).then(|| parse(svg)).flatten().and_then(|tree| {
        ["desc", "title"].into_iter().find_map(|name| tree.root_element().children().find(|node| node.has_tag_name(name))?.text().filter(|text| !text.is_empty()).map(EcoString::from))
    });
    let text = match description {
        None if source.trim_start().starts_with("---") => decode_frontmatter_controlled(source, control)?.and_then(|decoded| {
            let front = decoded.result.inspect_err(|message| tracing::warn!({ EXCEPTION_MESSAGE } = message, "cannot decode Mermaid frontmatter")).ok()?;
            serde_path_to_error::deserialize::<_, Metadata>(front.fields)
                .inspect_err(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "invalid Mermaid description"))
                .ok()
                .and_then(|fields| fields.description)
                .or(front.title)
                .map(EcoString::from)
        }),
        text => text,
    };
    Ok(text.unwrap_or_else(|| source.into()))
}

fn parse(svg: &str) -> Option<Document<'_>> { Document::parse(svg).inspect_err(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), "cannot parse rendered SVG")).ok() }
