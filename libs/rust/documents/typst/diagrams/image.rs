use std::borrow::Cow;
use std::sync::Arc;

use ecow::EcoString;
use merman::svg::{RenderResult, SvgPostprocessContext, SvgPostprocessor};
use merman::{OperationControl, SvgOutput};
use merman_core_preprocess::frontmatter::decode_frontmatter_controlled;
use roxmltree::Document;
use typst::foundations::{Bytes, Derived, Smart};
use typst::loading::{DataSource, LoadSource, Loaded};
use typst::syntax::{Span, Spanned};
use typst::visualize::{ImageElem, ImageFormat, VectorFormat};

use super::Diagram;

// --- [IMAGE] ---------------------------------------------------------------------------

struct Svg(Arc<SvgOutput>);

impl AsRef<str> for Svg {
    fn as_ref(&self) -> &str { self.0.svg() }
}

impl Diagram {
    pub(super) fn new(svg: SvgOutput, source: &str, control: &OperationControl) -> Self {
        let svg = Arc::new(svg);
        let data = Bytes::from_string(Svg(svg.clone()));
        let image = ImageElem::new(Derived::new(
            DataSource::Bytes(data.clone()),
            Loaded::new(Spanned::new(LoadSource::Bytes, Span::detached()), data),
        )).with_format(Smart::Custom(ImageFormat::Vector(VectorFormat::Svg)))
            .with_alt(Some(description(svg.svg(), source, control)));
        Self { svg, image }
    }
}

fn description(svg: &str, source: &str, control: &OperationControl) -> EcoString {
    let description = (svg.contains("<desc") || svg.contains("<title"))
        .then(|| Document::parse(svg).ok()).flatten()
        .and_then(|tree| ["desc", "title"].into_iter().find_map(|name| {
            tree.root_element().children().find(|node| node.has_tag_name(name))?.text().filter(|text| !text.is_empty()).map(EcoString::from)
        }));
    description.or_else(|| {
        source.trim_start().strip_prefix("---")?;
        let front = decode_frontmatter_controlled(source, control).ok()??.result.ok()?;
        front.fields.get("description").and_then(|value| value.as_str()).map(EcoString::from).or_else(|| front.title.map(EcoString::from))
    }).unwrap_or_else(|| source.into())
}

// --- [SANKEY] --------------------------------------------------------------------------

pub(super) struct SankeyLabels;

impl SvgPostprocessor for SankeyLabels {
    fn name(&self) -> &'static str { "sankey-label-lines" }

    fn process<'svg>(&self, svg: Cow<'svg, str>, _: &SvgPostprocessContext<'_>) -> RenderResult<Cow<'svg, str>> {
        let amended = Document::parse(&svg).ok().and_then(|tree| {
            let labels = tree.descendants().filter(|node| node.has_tag_name("text")).filter_map(|label| {
                let x = svg.get(label.attribute_node("x")?.range_value())?;
                let text = label.first_child().filter(|node| node.is_text() && node.next_sibling().is_none())?.range();
                let (name, value) = svg.get(text.clone())?.split_once('\n')?;
                Some((text, format!(r#"<tspan x="{x}" dy="-0.25em">{name}</tspan><tspan x="{x}" dy="1em">{value}</tspan>"#)))
            });
            let mut end = 0;
            let mut rendered = String::new();
            labels.for_each(|(range, replacement)| {
                rendered.extend(svg.get(end..range.start));
                rendered.push_str(&replacement);
                end = range.end;
            });
            (end > 0).then(|| {
                rendered.extend(svg.get(end..));
                rendered
            })
        });
        Ok(amended.map_or(svg, Cow::Owned))
    }
}
