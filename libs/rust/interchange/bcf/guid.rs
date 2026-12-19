use core::str::FromStr;
use core::{array, fmt};
use std::borrow::Cow;

use data_encoding::Encoding;
use newtype_uuid::TypedUuid;
use uuid::Uuid;

use crate::issues::Document;
use crate::markup::{Comment, DocumentReference, Topic, Viewpoint};
use crate::xml::Simple;
use crate::{Alphabet, BcfError, Constraint};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::From, derive_more::Display)]
pub enum Guid {
    #[display("topic {_0}")]
    Topic(TypedUuid<Topic>),
    #[display("comment {_0}")]
    Comment(TypedUuid<Comment>),
    #[display("viewpoint {_0}")]
    Viewpoint(TypedUuid<Viewpoint>),
    #[display("document {_0}")]
    Document(TypedUuid<Document>),
    #[display("document reference {_0}")]
    DocumentReference(TypedUuid<DocumentReference>),
}

const IFC_GUID: Encoding = data_encoding_macro::new_encoding! {
    symbols: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$",
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::From, derive_more::Into)]
pub struct IfcGuid(Uuid);

impl IfcGuid {
    pub const LENGTH: usize = 22;
}

impl FromStr for IfcGuid {
    type Err = BcfError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.as_bytes().as_array::<{ Self::LENGTH }>() {
            None => s.parse().map(Self).map_err(|source| BcfError::Uuid { text: s.into(), source }),
            Some(text) => {
                let mut bytes = [0; 18];
                IFC_GUID.decode_mut(&array::from_fn::<u8, 24, _>(|index| index.checked_sub(2).map_or(b'0', |at| text[at])), &mut bytes).map_err(|source| BcfError::Encoded {
                    alphabet: Alphabet::IfcGuid,
                    text: s.into(),
                    source: source.error,
                })?;
                match bytes {
                    [0, 0, uuid @ ..] => Ok(Self(Uuid::from_bytes(uuid))),
                    _ => Err(BcfError::Constrained(Constraint::IfcGuid(s.into()))),
                }
            }
        }
    }
}

impl fmt::Display for IfcGuid {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(IFC_GUID.encode_mut_str(&array::from_fn::<u8, 18, _>(|index| index.checked_sub(2).map_or(0, |at| self.0.as_bytes()[at])), &mut [0; 24]).split_at(2).1)
    }
}

impl Simple for IfcGuid {
    fn decode(text: &str) -> Result<Self, BcfError> { text.parse() }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}
