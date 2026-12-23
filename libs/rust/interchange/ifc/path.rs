use core::borrow::Borrow;
use core::str::FromStr;
use std::sync::Arc;

use itertools::Itertools as _;
use nonempty_collections::{NEVec, NonEmptyIterator as _, iter};
use serde_with::{DeserializeFromStr, SerializeDisplay};

use crate::IfcError;

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(
    validate(with = |name: &Arc<str>| -> Result<(), IfcError> { (!name.is_empty() && !name.contains('/')).ok_or_else(|| IfcError::Name { name: name.clone() }) }, error = IfcError),
    derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Display, AsRef, Deref, Borrow, Serialize, Deserialize)
)]
pub struct Name(Arc<str>);

impl Borrow<str> for Name {
    fn borrow(&self) -> &str { self }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, derive_more::AsRef, derive_more::Display, SerializeDisplay, DeserializeFromStr)]
#[display("{}", _0.iter().format("/"))]
pub struct Path(pub(crate) NEVec<Name>);

impl Path {
    #[must_use]
    pub fn head(&self) -> &Name { self.0.first() }

    pub(crate) fn parts(&self) -> &[Name] { self.0.iter().as_slice() }

    #[must_use]
    pub fn child(&self, name: Name) -> Self { Self(self.0.nonempty_iter().cloned().chain([name]).collect()) }

    #[must_use]
    pub(crate) fn join(&self, names: impl IntoIterator<Item = impl Borrow<Name>>) -> Self { Self(self.0.nonempty_iter().cloned().chain(names.into_iter().map(|name| name.borrow().clone())).collect()) }
}

impl Borrow<[Name]> for Path {
    fn borrow(&self) -> &[Name] { self.parts() }
}

impl FromStr for Path {
    type Err = IfcError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let (head, names) = s.split_once('/').map_or((s, None), |(head, names)| (head, Some(names)));
        iter::once(head).chain(names.into_iter().flat_map(|names| names.split('/'))).map(Arc::from).map(Name::try_new).collect::<Result<NEVec<_>, _>>().map(Self)
    }
}
