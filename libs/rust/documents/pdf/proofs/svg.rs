use color::{AlphaColor, Srgb};
use derive_where::derive_where;
use hayro_interpret::InterpreterSettings;
use hayro_svg::{RenderCache, SvgRenderSettings, convert};
use kurbo::Size;
use xot::{Node, Xot};

use crate::document::frame;
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive_where(Debug)]
pub struct SvgRenderer<'document> {
    document: &'document Document,
    #[derive_where(skip(Debug))]
    interpreter: InterpreterSettings,
    #[derive_where(skip(Debug))]
    cache: RenderCache<'document>,
}

impl<'document> SvgRenderer<'document> {
    #[must_use]
    pub fn new(document: &'document Document, interpreter: InterpreterSettings) -> Self {
        Self { document, interpreter, cache: RenderCache::new() }
    }

    pub fn render(&self, index: usize, background: AlphaColor<Srgb>) -> Result<String, PdfError> {
        let page = self.document.page(index)?;
        let (_, Size { width, height }) = frame(page);
        let content = convert(page, &self.cache, &self.interpreter, &SvgRenderSettings::default());
        let mut xml = Xot::new();
        let document = xml.parse(&content).map_err(xot::Error::from)?;
        let root = xml.document_element(document)?;
        attrs(&mut xml, root, [("width", format!("{width}pt")), ("height", format!("{height}pt"))]);
        let (color, alpha) = background.split();
        (alpha > 0.0).then(|| {
            let name = xml.add_name_ns("rect", xml.namespace_for_name(xml.get_element_name(root)));
            let backdrop = xml.new_element(name);
            attrs(&mut xml, backdrop, [("width", "100%".to_owned()), ("height", "100%".to_owned()), ("fill", format!("{:x}", color.to_rgba8())), ("fill-opacity", alpha.to_string())]);
            xml.prepend(root, backdrop)
        }).transpose()?;
        xml.to_string(document).map_err(PdfError::from)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn svg(document: &Document, index: usize, background: AlphaColor<Srgb>, interpreter: &InterpreterSettings) -> Result<String, PdfError> {
    SvgRenderer::new(document, interpreter.clone()).render(index, background)
}

fn attrs<const N: usize>(xml: &mut Xot, node: Node, attributes: [(&str, String); N]) {
    attributes.into_iter().for_each(|(name, value)| {
        let name = xml.add_name(name);
        xml.set_attribute(node, name, value);
    });
}
