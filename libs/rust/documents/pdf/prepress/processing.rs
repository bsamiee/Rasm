use core::iter;
use std::collections::{BTreeMap, HashSet};

use lopdf::{Dictionary, Object, ObjectId};

use crate::layers::{self, Group};
use crate::objects::{entry, nested, place};
use crate::{Document, PdfError};

// --- [VALUES] ---------------------------------------------------------------------------

const METADATA: &[u8] = b"GTS_Metadata";
const GROUP: &[u8] = b"GTS_ProcStepsGroup";
const KIND: &[u8] = b"GTS_ProcStepsType";
const COLORANT: &[u8] = b"GTS_ProcStepsColorant";
const DEFAULT: &[u8] = b"Default";

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash, strum::AsRefStr)]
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
        let group = self.as_ref().as_bytes();
        match self {
            Step::Structural(kind) => (group, Some(kind.as_ref().as_bytes()), None),
            Step::Positions(kind) => (group, Some(kind.as_ref().as_bytes()), None),
            Step::PlateMaking { kind, colorant } => (group, Some(kind.as_ref().as_bytes()), Some(colorant.as_ref())),
            Step::Dimensions | Step::Braille | Step::Legend | Step::White | Step::Varnish | Step::Primer => (group, None, None),
            Step::Extension { group, kind, colorant } => (group, kind.as_deref(), colorant.as_ref().map(Colorant::as_ref)),
        }
    }

    fn from_names(group: &[u8], kind: Option<&[u8]>, colorant: Option<&[u8]>) -> Self {
        let text = kind.and_then(|name| str::from_utf8(name).ok());
        match (group, kind, colorant) {
            (b"Structural", Some(_), None) if let Some(kind) = text.and_then(|name| name.parse().ok()) => Self::Structural(kind),
            (b"Positions", Some(_), None) if let Some(kind) = text.and_then(|name| name.parse().ok()) => Self::Positions(kind),
            (b"PlateMaking", Some(_), Some(colorant)) if let Some(kind) = text.and_then(|name| name.parse().ok()) => Self::PlateMaking { kind, colorant: colorant.into() },
            (b"Dimensions", None, None) => Self::Dimensions,
            (b"Braille", None, None) => Self::Braille,
            (b"Legend", None, None) => Self::Legend,
            (b"White", None, None) => Self::White,
            (b"Varnish", None, None) => Self::Varnish,
            (b"Primer", None, None) => Self::Primer,
            _ => Self::Extension { group: group.to_vec(), kind: kind.map(<[u8]>::to_vec), colorant: colorant.map(Colorant::from) },
        }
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

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Colorant(Vec<u8>);

impl Default for Colorant {
    fn default() -> Self { DEFAULT.into() }
}

impl AsRef<[u8]> for Colorant {
    fn as_ref(&self) -> &[u8] { self.0.as_slice() }
}

impl From<&[u8]> for Colorant {
    fn from(name: &[u8]) -> Self { Self(name.to_vec()) }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layer {
    pub id: ObjectId,
    pub group: Group,
    pub step: Step,
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub fn layers(document: &Document) -> Result<Vec<Layer>, PdfError> {
    let structure = document.structure()?;
    layers::entries(structure)?
        .into_iter()
        .map(|(id, group)| {
            let layer = structure.get_dictionary(id)?;
            let step = nested(structure, layer, &[METADATA])?.map(|metadata| {
                let name = |key| entry(structure, metadata, key)?.map(Object::as_name).transpose();
                name(GROUP)?.map(|group| Ok::<_, lopdf::Error>(Step::from_names(group, name(KIND)?, name(COLORANT)?))).transpose()
            }).transpose()?.flatten();
            Ok(step.map(|step| Layer { id, group, step }))
        })
        .filter_map(Result::transpose)
        .collect()
}

pub fn set(document: &Document, changes: impl IntoIterator<Item = (ObjectId, Option<Step>)>) -> Result<Document, PdfError> {
    let changes = changes.into_iter().collect::<BTreeMap<_, _>>();
    match changes.is_empty() {
        true => Ok(document.clone()),
        false => document.revise(|prior, delta| {
            let registered = layers::identifiers(prior)?.collect::<Result<HashSet<_>, _>>()?;
            changes.into_iter().map(|(id, step)| {
                registered.contains(&id).then_some(()).ok_or(PdfError::Group(id))?;
                edit(prior, id, step.as_ref())
            }).filter_map(Result::transpose).try_for_each(|updated| updated.map(|(id, layer)| delta.set_object(id, layer)))
        }).map(|(document, ())| document),
    }
}

fn edit(structure: &lopdf::Document, id: ObjectId, step: Option<&Step>) -> Result<Option<(ObjectId, Dictionary)>, PdfError> {
    let reference = Object::Reference(id);
    let (actual, layer) = structure.dereference(&reference)?;
    let layer = layer.as_dict()?;
    let metadata = nested(structure, layer, &[METADATA])?;
    let mut edited = metadata.cloned().unwrap_or_default();
    let names = step.map(|step| {
        let (group, kind, colorant) = step.names();
        match colorant {
            Some(name) if matches!(name, [] | b"All" | b"None") || name.contains(&0) => Err(PdfError::ProcessingColorant(name.to_vec())),
            _ => Ok([Some(group), kind, colorant]),
        }
    }).transpose()?.unwrap_or_default();
    iter::zip([GROUP, KIND, COLORANT], names).for_each(|(key, value)| place(&mut edited, key, value.map(|value| Object::Name(value.to_vec()))));
    Ok((metadata != Some(&edited) && (metadata.is_some() || !edited.is_empty())).then(|| {
        let mut layer = layer.clone();
        let next = (!edited.is_empty()).then_some(Object::Dictionary(edited));
        place(&mut layer, METADATA, next);
        (actual.unwrap_or(id), layer)
    }))
}

pub fn for_colorant<'layers, 'colorant>(layers: &'layers [Layer], colorant: &'colorant [u8]) -> impl Iterator<Item = &'layers Layer> + use<'layers, 'colorant> {
    let named = layers.iter().filter_map(|layer| {
        let (group, kind, ink) = layer.step.names();
        ink.filter(|&ink| ink != DEFAULT && ink == colorant).map(|_| (group, kind))
    }).collect::<HashSet<_>>();
    layers.iter().filter(move |layer| match layer.step.names() {
        (_, _, None) => true,
        (group, kind, Some(DEFAULT)) => !named.contains(&(group, kind)),
        (_, _, Some(ink)) => colorant == ink,
    })
}
