use core::iter;
use std::collections::{BTreeMap, HashSet};

use hayro_syntax::object::dict::keys::NONE;
use lopdf::{Dictionary, Object, ObjectId};

use crate::layers::{self, Group};
use crate::objects::{entry, nested, place};
use crate::{Document, PdfError};

// --- [VALUES] --------------------------------------------------------------------------

const COLORANT: &[u8] = b"GTS_ProcStepsColorant";
const DEFAULT: &[u8] = b"Default";
const GROUP: &[u8] = b"GTS_ProcStepsGroup";
const KIND: &[u8] = b"GTS_ProcStepsType";
const METADATA: &[u8] = b"GTS_Metadata";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layer {
    pub id: ObjectId,
    pub group: Group,
    pub step: Step,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, strum::AsRefStr, strum::EnumDiscriminants)]
#[strum_discriminants(name(Category), derive(strum::EnumString), vis())]
pub enum Step {
    Structural(Structural),
    Positions(Position),
    PlateMaking { kind: PlateMaking, colorant: Colorant },
    Dimensions,
    Braille,
    Legend,
    White,
    Varnish,
    Primer,
    Extension { group: Vec<u8>, kind: Option<Vec<u8>>, colorant: Option<Colorant> },
}

impl Step {
    #[must_use]
    pub fn names(&self) -> (&[u8], Option<&[u8]>, Option<&[u8]>) {
        let standard = self.as_ref().as_bytes();
        match self {
            Self::Structural(kind) => (standard, Some(kind.as_ref().as_bytes()), None),
            Self::Positions(kind) => (standard, Some(kind.as_ref().as_bytes()), None),
            Self::PlateMaking { kind, colorant } => (standard, Some(kind.as_ref().as_bytes()), Some(colorant.as_ref())),
            Self::Dimensions | Self::Braille | Self::Legend | Self::White | Self::Varnish | Self::Primer => (standard, None, None),
            Self::Extension { group, kind, colorant } => (group, kind.as_deref(), colorant.as_ref().map(Colorant::as_ref)),
        }
    }

    fn read(structure: &lopdf::Document, id: ObjectId) -> Result<Option<Self>, PdfError> {
        let metadata = nested(structure, structure.get_dictionary(id)?, &[METADATA])?;
        let name = |key| attribute(structure, metadata, key);
        name(GROUP)?
            .map(|group| {
                let subtype = name(KIND)?;
                let colorant = name(COLORANT)?.map(Colorant::try_from).transpose()?;
                let category = match str::from_utf8(group) {
                    Ok(text) if let Ok(parsed) = text.parse() => parsed,
                    _ => Category::Extension,
                };
                let extension = |ink| Self::Extension { group: group.to_vec(), kind: subtype.map(<[u8]>::to_vec), colorant: ink };
                Ok(match (subtype.map(str::from_utf8), colorant) {
                    (None, None) => match category {
                        Category::Dimensions => Self::Dimensions,
                        Category::Braille => Self::Braille,
                        Category::Legend => Self::Legend,
                        Category::White => Self::White,
                        Category::Varnish => Self::Varnish,
                        Category::Primer => Self::Primer,
                        Category::Structural | Category::Positions | Category::PlateMaking | Category::Extension => extension(None),
                    },
                    (Some(Ok(text)), None)
                        if category == Category::Structural
                            && let Ok(kind) = text.parse() =>
                        Self::Structural(kind),
                    (Some(Ok(text)), None)
                        if category == Category::Positions
                            && let Ok(kind) = text.parse() =>
                        Self::Positions(kind),
                    (Some(Ok(text)), Some(ink))
                        if category == Category::PlateMaking
                            && let Ok(kind) = text.parse() =>
                        Self::PlateMaking { kind, colorant: ink },
                    (_, ink) => extension(ink),
                })
            })
            .transpose()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::AsRefStr, strum::EnumString)]
pub enum Structural {
    Cutting,
    Creasing,
    Folding,
    Drilling,
    Gluing,
    FoilStamping,
    Debossing,
    Perforating,
    Bleed,
    VarnishFree,
    InkFree,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::AsRefStr, strum::EnumString)]
pub enum Position {
    Hologram,
    Barcode,
    ContentArea,
    CodingMarking,
    StationInfo,
    PlateStamping,
    OverstepArea,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::AsRefStr, strum::EnumString)]
pub enum PlateMaking {
    Cutting,
    Bleed,
    NoMark,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct Colorant(Option<Box<[u8]>>);

impl AsRef<[u8]> for Colorant {
    fn as_ref(&self) -> &[u8] { self.0.as_deref().unwrap_or(DEFAULT) }
}

impl TryFrom<&[u8]> for Colorant {
    type Error = PdfError;

    fn try_from(value: &[u8]) -> Result<Self, Self::Error> {
        match value {
            DEFAULT => Ok(Self::default()),
            _ if matches!(value, [] | b"All" | NONE) || value.contains(&0) => Err(PdfError::ProcessingColorant(value.to_vec())),
            _ => Ok(Self(Some(value.into()))),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYER_SELECTION]

pub fn layers(document: &Document) -> Result<Vec<Layer>, PdfError> {
    let structure = document.structure()?;
    layers::entries(structure)?.into_iter().filter_map(|(id, group)| Step::read(structure, id).map(|step| step.map(|step| Layer { id, group, step })).transpose()).collect()
}

pub fn for_colorant(layers: &[Layer], colorant: impl AsRef<[u8]>) -> impl Iterator<Item = &Layer> {
    let named = layers
        .iter()
        .filter_map(|layer| {
            let (group, kind, ink) = layer.step.names();
            ink.filter(|&ink| ink != DEFAULT && ink == colorant.as_ref()).map(|_| (group, kind))
        })
        .collect::<HashSet<_>>();
    layers.iter().filter(move |layer| match layer.step.names() {
        (_, _, None) => true,
        (group, kind, Some(DEFAULT)) => !named.contains(&(group, kind)),
        (_, _, Some(ink)) => colorant.as_ref() == ink,
    })
}

// --- [STEP_ASSIGNMENT]

pub fn set(document: &Document, changes: impl IntoIterator<Item = (ObjectId, Option<Step>)>) -> Result<Document, PdfError> {
    let changes = changes.into_iter().collect::<BTreeMap<_, _>>();
    match changes.first_key_value() {
        None => Ok(document.clone()),
        Some(_) => document.revise(|prior, delta| assign(prior, delta, changes)).map(|(document, ())| document),
    }
}

fn assign(prior: &lopdf::Document, delta: &mut lopdf::Document, mut changes: BTreeMap<ObjectId, Option<Step>>) -> Result<(), PdfError> {
    layers::identifiers(prior)?.try_for_each(|reference| {
        let id = reference?;
        changes.remove(&id).map_or(Ok(()), |step| edit(prior, delta, id, step.as_ref()))
    })?;
    changes.first_key_value().map_or(Ok(()), |(&id, _)| Err(PdfError::Group(id)))
}

fn edit(structure: &lopdf::Document, delta: &mut lopdf::Document, id: ObjectId, step: Option<&Step>) -> Result<(), PdfError> {
    let reference = Object::Reference(id);
    let (actual, layer) = structure.dereference(&reference)?;
    let layer = layer.as_dict()?;
    let metadata = nested(structure, layer, &[METADATA])?;
    let names = step.map(Step::names).map_or_default(|(group, kind, ink)| [Some(group), kind, ink]);
    let mut edited = None;
    iter::zip([GROUP, KIND, COLORANT], names).try_for_each(|(key, name)| {
        let previous = attribute(structure, metadata, key)?;
        (previous != name).then(|| place(edited.get_or_insert_with(|| metadata.cloned().unwrap_or_default()), key, name.map(|value| Object::Name(value.to_vec()))));
        Ok::<_, lopdf::Error>(())
    })?;
    edited.into_iter().for_each(|fields| {
        let mut layer = layer.clone();
        place(&mut layer, METADATA, (!fields.is_empty()).then_some(Object::Dictionary(fields)));
        delta.set_object(actual.unwrap_or(id), layer);
    });
    Ok(())
}

fn attribute<'doc>(structure: &'doc lopdf::Document, metadata: Option<&'doc Dictionary>, key: &[u8]) -> Result<Option<&'doc [u8]>, lopdf::Error> {
    metadata.map(|fields| entry(structure, fields, key)).transpose()?.flatten().map(Object::as_name).transpose()
}
