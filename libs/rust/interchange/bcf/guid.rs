use core::fmt;
use core::str::FromStr;
use std::borrow::Cow;

use data_encoding::{DecodeError, Encoding};
use newtype_uuid::{TypedUuid, TypedUuidKind, TypedUuidTag};
use uuid::Uuid;

use crate::issues::Document;
use crate::markup::{Comment, DocumentReference, Topic, Viewpoint};
use crate::xml::Simple;
use crate::{Alphabet, BcfError, Constraint};

// --- [VALUES] --------------------------------------------------------------------------

const IFC_GUID: Encoding = data_encoding_macro::new_encoding! {
    symbols: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$",
};

// --- [TYPES] ---------------------------------------------------------------------------

macro_rules! guids {
    ($($kind:ident($tag:literal $(, $suffix:literal)?)),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::From, derive_more::Display)]
        pub enum Guid {
            $(
                #[display("{} {_0}", concat!($tag $(, " ", $suffix)?))]
                $kind(TypedUuid<$kind>),
            )+
        }

        $(
            impl TypedUuidKind for $kind {
                fn tag() -> TypedUuidTag { const { TypedUuidTag::new(concat!($tag $(, "_", $suffix)?)) } }
            }
        )+
    };
}

guids! { Topic("topic"), Comment("comment"), Viewpoint("viewpoint"), Document("document"), DocumentReference("document", "reference") }

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::From, derive_more::Into)]
pub struct IfcGuid(Uuid);

impl IfcGuid {
    pub const LENGTH: usize = 22;
    const PREFIX: usize = 2;
}

impl FromStr for IfcGuid {
    type Err = BcfError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.as_bytes().as_array::<{ Self::LENGTH }>() {
            None => s.parse().map(Self).map_err(|source| BcfError::Uuid { text: s.into(), source }),
            Some(text) => {
                let mut encoded = [b'0'; Self::LENGTH + Self::PREFIX];
                encoded[Self::PREFIX..].copy_from_slice(text);
                let mut bytes = [0; size_of::<uuid::Bytes>() + Self::PREFIX];
                IFC_GUID.decode_mut(&encoded, &mut bytes).map_err(|source| BcfError::Encoded {
                    alphabet: Alphabet::IfcGuid,
                    text: s.into(),
                    source: DecodeError { position: source.error.position - Self::PREFIX, ..source.error },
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
        let mut bytes = [0; size_of::<uuid::Bytes>() + Self::PREFIX];
        bytes[Self::PREFIX..].copy_from_slice(self.0.as_bytes());
        let mut encoded = [0; Self::LENGTH + Self::PREFIX];
        f.write_str(IFC_GUID.encode_mut_str(&bytes, &mut encoded).split_at(Self::PREFIX).1)
    }
}

impl Simple for IfcGuid {
    fn decode(text: &str) -> Result<Self, BcfError> { text.parse() }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.to_string()) }
}
