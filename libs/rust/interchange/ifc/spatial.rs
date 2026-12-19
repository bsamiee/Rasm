use core::num::NonZero;
use core::{iter, ptr};
use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::sync::Arc;

use indexmap::IndexMap;
use itertools::{Either, Itertools as _};
use nonempty_collections::{NESet, NEVec};
use petgraph::graphmap::DiGraphMap;
use serde::{Deserialize, Deserializer, Serialize};
use strum::VariantArray as _;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use url::Url;
use validated::Validated;

use crate::schemas::{Attribute as _, Target, decode, id, record};
use crate::{Composed, IfcError, Model, Path};

// --- [TYPES] ---------------------------------------------------------------------------

#[id("bsi::ifc::system::flowdirection")]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum FlowDirection {
    Source,
    Sink,
    SourceAndSink,
    NotDefined,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::EnumString)]
pub enum Kind {
    Project,
    Site,
    Facility,
    Building,
    Bridge,
    MarineFacility,
    Railway,
    Road,
    FacilityPartCommon,
    BuildingStorey,
    BridgePart,
    MarinePart,
    RailwayPart,
    RoadPart,
    Space,
    SpatialZone,
    ExternalSpatialElement,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::IntoStaticStr, strum::VariantArray)]
pub enum Link {
    #[strum(serialize = "bsi::ifc::system::connectsto")]
    ConnectsTo,
    #[strum(serialize = "bsi::ifc::system::partofsystem")]
    PartOfSystem,
    #[strum(serialize = "bsi::ifc::system::servicesfacility")]
    ServicesFacility,
}

// --- [MODELS] --------------------------------------------------------------------------

#[id("bsi::ifc::class")]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Class {
    pub code: Box<str>,
    pub uri: Url,
}

#[id("bsi::ifc::material")]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Material(pub Class);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Relation<'model> {
    Aggregates,
    Contains,
    Bounds { boundary: &'model Path },
    Link(Link),
}

#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(untagged, deny_unknown_fields, expecting = "latitude and longitude or eastings and northings with an optional height, or a height alone")]
pub enum Coordinates {
    Geographic {
        #[serde(deserialize_with = "plane_angle")]
        latitude: Angle,
        #[serde(deserialize_with = "plane_angle")]
        longitude: Angle,
        height: Option<Length>,
    },
    Projected {
        eastings: Length,
        northings: Length,
        height: Option<Length>,
    },
    Vertical {
        height: Length,
    },
}

#[id("bsi::ifc::spaceBoundary")]
#[derive(Debug, Deserialize)]
pub struct SpaceBoundary {
    #[serde(rename = "relatedelement")]
    related_element: Target,
    #[serde(rename = "relatingspace")]
    relating_space: Target,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLASSIFICATION]

pub fn kind(node: &Composed) -> Result<Option<Kind>, IfcError> { Class::read(node).map(|class| class.and_then(|class| entity(&class)?.parse().ok())) }

pub(crate) fn entity(Class { code, .. }: &Class) -> Option<&str> { code.trim_end_matches(|letter: char| letter.is_ascii_uppercase() || letter == '_').strip_prefix("Ifc") }

pub fn classifications(node: &Composed) -> Result<IndexMap<&str, Class>, NEVec<IfcError>> {
    node.attributes.iter().filter_map(|(id, value)| id.strip_suffix("::class").map(|namespace| decode(node, id, value).map(|class| (namespace, class)))).collect::<Validated<IndexMap<_, _>, _>>().ok()
}

pub fn classified<'model>(model: &'model Model, code: &str) -> Result<Vec<&'model Composed>, NEVec<IfcError>> {
    model.holding(Class::ID).filter_map(|node| Class::read(node).map(|class| class.is_some_and(|class| &*class.code == code).then_some(node)).transpose()).collect::<Validated<Vec<_>, _>>().ok()
}

// --- [RELATIONS]

pub fn relations<'model>(model: &'model Model) -> Result<DiGraphMap<&'model Path, NESet<Relation<'model>>>, NEVec<IfcError>> {
    let resolved = |Target { reference }: Target| model.get(&reference).map(|target| &target.path);
    let bounded = |node: &'model Composed, value| match decode(node, SpaceBoundary::ID, value) {
        Err(error) => Validated::fail(error),
        Ok(SpaceBoundary { related_element, relating_space }) =>
            Validated::from(resolved(related_element)).map2(Validated::from(resolved(relating_space)), |element, space| Vec::from([(element, space, Relation::Bounds { boundary: &node.path })])),
    };
    let linked = |node: &'model Composed, link: Link, value| {
        decode::<Vec<Target>>(node, link.into(), value)
            .map_or_else(Validated::fail, |targets| targets.into_iter().map(|target| Ok::<_, IfcError>((&node.path, resolved(target)?, Relation::Link(link)))).collect::<Validated<Vec<_>, _>>())
    };
    let classified = model.holding(Class::ID).map(|node| kind(node).map(|spatial| (ptr::from_ref(node), (node, spatial)))).collect::<Validated<IndexMap<_, _>, _>>();
    let stated = model
        .attributed(iter::once((SpaceBoundary::ID, None)).chain(Link::VARIANTS.iter().map(|&link| (link.into(), Some(link)))))
        .map(|(node, link, value)| match link {
            Some(link) => linked(node, link, value),
            None => bounded(node, value),
        })
        .collect::<Validated<Vec<Vec<_>>, _>>();
    classified
        .map2(stated, |classified, stated| {
            let decomposed = classified.values().flat_map(|&(node, parent)| node.children.values().map(move |child| (node, parent, child))).filter_map(|(node, parent, child)| {
                match (parent, classified.get(&Arc::as_ptr(child))) {
                    (_, None) => None,
                    (Some(_), Some(&(_, None))) => Some((&node.path, &child.path, Relation::Contains)),
                    (None, Some(_)) | (Some(_), Some(&(_, Some(_)))) => Some((&node.path, &child.path, Relation::Aggregates)),
                }
            });
            let mut graph = DiGraphMap::<_, NESet<_>>::new();
            classified.values().for_each(|(node, _)| _ = graph.add_node(&node.path));
            decomposed.chain(stated.into_iter().flatten()).for_each(|(from, to, relation)| match graph.edge_weight_mut(from, to) {
                Some(relations) => _ = relations.insert(relation),
                None => drop(graph.add_edge(from, to, NESet::new(relation))),
            });
            graph
        })
        .ok()
}

pub fn network<'model>(model: &'model Model) -> Result<DiGraphMap<&'model Path, ()>, NEVec<IfcError>> {
    let owners = |port: &'model Composed| {
        let mut parents = model.parents(&port.path).map(|owner| &owner.path).peekable();
        match parents.peek() {
            Some(_) => Either::Left(parents),
            None => Either::Right(iter::once(&port.path)),
        }
    };
    let mut directions = HashMap::new();
    let mut direction = |node: &'model Composed| match directions.entry(ptr::from_ref(node)) {
        Entry::Occupied(held) => Ok(*held.get()),
        Entry::Vacant(vacant) => FlowDirection::read(node).map(|direction| *vacant.insert(direction)),
    };
    let mut oriented = |from: &'model Composed, Target { reference }: Target| -> Result<[Option<(&'model Composed, &'model Composed)>; 2], IfcError> {
        use FlowDirection::{NotDefined, Sink, Source, SourceAndSink};
        let to = model.get(&reference)?;
        Ok(match (direction(from)?, direction(to)?) {
            (Some(Source), Some(Source | Sink | SourceAndSink | NotDefined) | None) | (Some(Sink | SourceAndSink | NotDefined) | None, Some(Sink)) => [Some((from, to)), None],
            (Some(Sink), Some(Source | SourceAndSink | NotDefined) | None) | (Some(SourceAndSink | NotDefined) | None, Some(Source)) => [Some((to, from)), None],
            (Some(SourceAndSink | NotDefined) | None, Some(SourceAndSink | NotDefined) | None) => [Some((from, to)), Some((to, from))],
        })
    };
    model
        .holding(Link::ConnectsTo.into())
        .flat_map(|port| match record::<Vec<Target>>(port, Link::ConnectsTo.into()) {
            Ok(targets) => Either::Left(targets.into_iter().flatten().map(move |target| (port, target)).map(Ok)),
            Err(error) => Either::Right(iter::once(Err(error))),
        })
        .map(|target| target.and_then(|(port, target)| oriented(port, target)))
        .collect::<Validated<Vec<_>, _>>()
        .map(|ports| ports.into_iter().flatten().flatten().flat_map(|(from, to)| owners(from).cartesian_product(owners(to))).collect())
        .ok()
}

// --- [GEOREFERENCE]

pub fn georeference(node: &Composed) -> Result<IndexMap<NonZero<u32>, Coordinates>, NEVec<IfcError>> {
    node.attributes
        .iter()
        .filter_map(|(id, value)| id.strip_prefix("epsg").map(|digits| (id, value, digits)))
        .map(|(id, value, digits)| {
            Validated::from(digits.parse::<NonZero<u32>>().map_err(|source| IfcError::Epsg { node: node.path.clone(), attribute: id.clone(), source }))
                .map2(Validated::from(decode(node, id, value)), |code, coordinates| (code, coordinates))
        })
        .collect::<Validated<IndexMap<_, _>, _>>()
        .ok()
}

fn plane_angle<'de, D>(deserializer: D) -> Result<Angle, D::Error>
where D: Deserializer<'de> {
    f64::deserialize(deserializer).map(Angle::new::<degree>)
}
