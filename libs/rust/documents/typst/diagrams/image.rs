use std::sync::Arc;

use merman::{DiagramFamilyId, OperationControl, SvgOutput};
use merman::model::runtime::RuntimeValueSource;
use merman_core_preprocess::frontmatter::decode_frontmatter_controlled;
use roxmltree::Document;
use typst::foundations::{Bytes, IntoValue as _, Str, Value, dict};

use super::mermaid_source;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(super) struct Image {
    pub output: Arc<SvgOutput>,
    pub value: Value,
}

struct Svg(Arc<SvgOutput>);

impl AsRef<str> for Svg {
    fn as_ref(&self) -> &str { self.0.svg() }
}

impl Image {
    pub(super) fn new(output: SvgOutput, text: &Str, control: &OperationControl) -> Self {
        let output = Arc::new(output);
        let svg = output.svg();
        let sankey = output.evidence().family_id() == DiagramFamilyId::SANKEY;
        let tree = (sankey || svg.contains("<desc") || svg.contains("<title")).then(|| Document::parse(svg).ok()).flatten();
        let alt = tree.as_ref().and_then(|tree| {
            ["desc", "title"].into_iter().find_map(|name| {
                tree.root_element().children().find(|node| node.has_tag_name(name))?.text().filter(|text| !text.is_empty()).map(Str::from)
            })
        }).or_else(|| {
            let source = mermaid_source(text);
            source.trim_start().strip_prefix("---")?;
            let front = decode_frontmatter_controlled(source, control).ok()??.result.ok()?;
            front.fields.get("description").and_then(|value| value.as_str()).map(Str::from).or_else(|| front.title.map(Str::from))
        }).unwrap_or_else(|| text.clone());
        let data = tree.as_ref().filter(|_| sankey).and_then(multiline).unwrap_or_else(|| Bytes::from_string(Svg(output.clone())));
        Self { output, value: dict! { "alt" => alt, "data" => data }.into_value() }
    }

    pub(super) fn reusable(&self) -> bool {
        let context = self.output.evidence().operation_context();
        context.clock_source() != RuntimeValueSource::System && context.random_source() != RuntimeValueSource::System
    }
}

// --- [LABELS] --------------------------------------------------------------------------

fn multiline(tree: &Document<'_>) -> Option<Bytes> {
    let svg = tree.input_text();
    let labels = tree.descendants().filter(|node| node.has_tag_name("text")).filter_map(|label| {
        let x = &svg[label.attribute_node("x")?.range_value()];
        let text = label.first_child().filter(|node| node.is_text() && node.next_sibling().is_none())?.range();
        let (name, value) = svg[text.clone()].split_once('\n')?;
        Some((text, format!(r#"<tspan x="{x}" dy="-0.25em">{name}</tspan><tspan x="{x}" dy="1em">{value}</tspan>"#)))
    });
    let mut end = 0;
    let mut rendered = String::new();
    labels.for_each(|(range, replacement)| {
        rendered.push_str(&svg[end..range.start]);
        rendered.push_str(&replacement);
        end = range.end;
    });
    (end > 0).then(|| {
        rendered.push_str(&svg[end..]);
        Bytes::from_string(rendered)
    })
}
