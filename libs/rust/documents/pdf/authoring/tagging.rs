use core::{iter, mem};

use krilla::surface::Surface;
use krilla::tagging::{ContentTag, Identifier, Node, Tag, TagGroup};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Leaves<'layer> {
    name: &'layer str,
    graphics: Vec<Node>,
    nodes: Vec<Node>,
    open: bool,
}

impl<'layer> Leaves<'layer> {
    pub(super) const fn new(name: &'layer str) -> Self { Self { name, graphics: Vec::new(), nodes: Vec::new(), open: false } }

    pub(super) fn graphic(&mut self, surface: &mut Surface<'_>) { (!mem::replace(&mut self.open, true)).then(|| self.graphics.push(surface.start_tagged(ContentTag::Other).into())); }

    pub(super) fn close(&mut self, surface: &mut Surface<'_>) { mem::take(&mut self.open).then(|| surface.end_tagged()); }

    pub(super) fn run(&mut self, surface: &mut Surface<'_>, draw: impl FnOnce(&mut Surface<'_>)) {
        self.close(surface);
        self.figure();
        let identifier = surface.start_tagged(ContentTag::Other);
        draw(surface);
        surface.end_tagged();
        self.nodes.push(TagGroup::with_children(Tag::P, vec![identifier.into()]).into());
    }

    fn figure(&mut self) { (!self.graphics.is_empty()).then(|| self.nodes.push(TagGroup::with_children(Tag::Figure(Some(self.name.to_owned())), mem::take(&mut self.graphics)).into())); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn part<'layer>(layers: impl IntoIterator<Item = Leaves<'layer>>, links: impl IntoIterator<Item = Identifier>) -> Node {
    let drawn = layers.into_iter().flat_map(|mut layer| {
        layer.figure();
        layer.nodes
    });
    let linked = links.into_iter().map(|identifier| Node::from(TagGroup::with_children(Tag::Link, vec![identifier.into()])));
    TagGroup::with_children(Tag::Part, iter::chain(drawn, linked).collect()).into()
}
