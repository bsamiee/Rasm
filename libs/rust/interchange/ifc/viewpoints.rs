use itertools::EitherOrBoth;
use rasm_bcf::{BcfError, Components, IfcGuid, Presentation, Text, ViewSetupHint, presentation};
use uuid::Uuid;
use uuid::fmt::Hyphenated;

use crate::schemas::{Attribute as _, attribute};
use crate::spatial::{Class, SpaceBoundary, entity};
use crate::{Composed, IfcError, Model, Path};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn node_presentation(components: &Components) -> impl Fn(&Composed) -> Result<Option<Presentation>, IfcError> {
    let present = presentation(components);
    move |node| hint(node).map(|hint| present(reference(&node.path).as_ref(), hint))
}

#[must_use]
pub fn reference(path: &Path) -> Option<EitherOrBoth<IfcGuid, Text>> {
    let head = path.head();
    match head.len() {
        IfcGuid::LENGTH | Hyphenated::LENGTH => match head.parse() {
            Ok(guid) => Some(EitherOrBoth::Left(guid)),
            Err(
                BcfError::Constrained(_)
                | BcfError::Uuid { .. }
                | BcfError::Encoded { .. }
                | BcfError::Number { .. }
                | BcfError::Integer { .. }
                | BcfError::Timestamp { .. }
                | BcfError::Uri { .. }
                | BcfError::Size { .. }
                | BcfError::Version { .. }
                | BcfError::Archive { .. }
                | BcfError::Entry { .. }
                | BcfError::Xml { .. }
                | BcfError::Element { .. }
                | BcfError::Content { .. }
                | BcfError::Duplicate { .. }
                | BcfError::Dangling { .. },
            ) => None,
        },
        _ => None,
    }
}

#[must_use]
pub fn referent<'model>(model: &'model Model, reference: &EitherOrBoth<IfcGuid, Text>) -> Option<&'model Composed> {
    let &identity = reference.as_ref().left()?;
    let mut text = [0; Hyphenated::LENGTH];
    model.head(Uuid::from(identity).hyphenated().encode_lower(&mut text)).or_else(|| model.head(&identity.to_string()))
}

pub fn hint(node: &Composed) -> Result<Option<ViewSetupHint>, IfcError> {
    attribute::<Class>(node).map(|class| match class.as_ref().and_then(entity) {
        Some("Space") => Some(ViewSetupHint::Spaces),
        Some("OpeningElement" | "OpeningStandardCase") => Some(ViewSetupHint::Openings),
        Some(_) | None => node.attributes.contains_key(SpaceBoundary::ID).then_some(ViewSetupHint::SpaceBoundaries),
    })
}
