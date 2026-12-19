use itertools::EitherOrBoth;
use rasm_bcf::visualization::{Components, Presentation, ViewSetupHint};
use rasm_bcf::{IfcGuid, Text};
use uuid::Uuid;
use uuid::fmt::Hyphenated;

use crate::schemas::Attribute as _;
use crate::spatial::{Class, SpaceBoundary, entity};
use crate::{Composed, IfcError, Model, Path};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn node_presentation(components: &Components) -> impl Fn(&Composed) -> Result<Option<Presentation>, IfcError> {
    let present = components.presentation();
    move |node| hint(node).map(|hint| present(reference(&node.path).as_ref(), hint))
}

#[must_use]
pub fn reference(path: &Path) -> Option<EitherOrBoth<IfcGuid, Text>> {
    let head = path.head();
    match head.len() {
        IfcGuid::LENGTH | Hyphenated::LENGTH if let Ok(identity) = head.parse() => Some(EitherOrBoth::Left(identity)),
        _ => None,
    }
}

#[must_use]
pub fn referent<'model>(model: &'model Model, reference: &EitherOrBoth<IfcGuid, Text>) -> Option<&'model Composed> {
    let &identity = reference.as_ref().left()?;
    let mut text = [0; Hyphenated::LENGTH];
    let uuid = Uuid::from(identity).hyphenated();
    model.head(uuid.encode_lower(&mut text)).or_else(|| model.head(&identity.to_string())).or_else(|| model.head(uuid.encode_upper(&mut text)))
}

pub fn hint(node: &Composed) -> Result<Option<ViewSetupHint>, IfcError> {
    Class::read(node).map(|class| match class.as_ref().and_then(entity) {
        Some("Space") => Some(ViewSetupHint::Spaces),
        Some("OpeningElement" | "OpeningStandardCase") => Some(ViewSetupHint::Openings),
        Some(_) | None => node.attributes.contains_key(SpaceBoundary::ID).then_some(ViewSetupHint::SpaceBoundaries),
    })
}
