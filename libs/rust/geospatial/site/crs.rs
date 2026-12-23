use core::iter;
use std::borrow::Cow;
use std::path::{Path, PathBuf};

use geo_types::{Rect, coord};
use proj::wkt::WktVersion;
use proj::{Area, Identifier, Proj, ProjCreateError, ProjError};
use serde::{Deserialize, Serialize};
use serde_core::{Deserializer, de};

use crate::location::half_turn;
use crate::{Position, SiteError};

// --- [MODULES] -------------------------------------------------------------------------

mod projection;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
pub enum Operation {
    #[display("{_0}")]
    Crs(Crs),
    #[display("transformation from {} to {}", _0[0], _0[1])]
    Transformation([Crs; 2]),
    #[display("resource directory {}", _0.display())]
    Search(PathBuf),
}

#[derive(derive_more::Debug)]
pub enum Encoding {
    Wkt(#[debug(skip)] Option<WktVersion>),
    Projjson,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Extent {
    pub description: Option<String>,
    pub bounds: Vec<Rect<f64>>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct Context<'path> {
    pub area: Option<Area>,
    pub search_path: Option<&'path Path>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display, derive_more::AsRef, Serialize)]
#[as_ref(str)]
pub struct Crs(Cow<'static, str>);

impl Crs {
    pub const WGS84: Self = Self(Cow::Borrowed("EPSG:4326"));

    #[must_use]
    pub fn universal(position: Position) -> Self {
        let (east, north) = position.0.x_y();
        let zone = match (north, east) {
            (56.0..64.0, 3.0..12.0) => 32,
            (72.0.., 0.0..9.0) => 31,
            (72.0.., 9.0..21.0) => 33,
            (72.0.., 21.0..33.0) => 35,
            (72.0.., 33.0..42.0) => 37,
            _ => (east.floor() + 180.0).rem_euclid(360.0).div_euclid(6.0).to_int_saturating::<u32>() + 1,
        };
        let code = match north {
            84.0.. => 32_661,
            ..-80.0 => 32_761,
            ..0.0 => 32_700_u32 + zone,
            _ => 32_600_u32 + zone,
        };
        Self(Cow::Owned(format!("EPSG:{code}")))
    }

    pub fn area_of_use(&self) -> Result<Extent, SiteError> {
        match self.proj()?.area_of_use() {
            Ok((area, description)) => Ok(Extent { description, bounds: area.into_iter().flat_map(|Area { north, south, east, west }| rects([west, south, east, north])).collect() }),
            Err(ProjError::UnknownAreaOfUse) => Ok(Extent { description: None, bounds: Vec::new() }),
            Err(source) => Err(self.failed()(source)),
        }
    }

    pub fn encode(&self, encoding: Encoding) -> Result<String, SiteError> {
        let proj = self.proj()?;
        match encoding {
            Encoding::Wkt(version) => proj.as_wkt(version, None),
            Encoding::Projjson => proj.to_projjson(None, None, None),
        }
        .map_err(self.failed())
    }

    pub fn projection(&self, context: Context<'_>) -> Result<Projection, SiteError> { Projection::new(self, context) }

    fn proj(&self) -> Result<Proj, SiteError> { Proj::new(self.as_ref()).map_err(self.refused()) }

    fn refused(&self) -> impl Fn(ProjCreateError) -> SiteError + Copy { move |source| SiteError::Create { operation: Operation::Crs(self.clone()), source } }

    fn failed(&self) -> impl Fn(ProjError) -> SiteError { move |source| SiteError::Proj { operation: Operation::Crs(self.clone()), source } }
}

impl TryFrom<Cow<'static, str>> for Crs {
    type Error = SiteError;

    fn try_from(value: Cow<'static, str>) -> Result<Self, SiteError> {
        let crs = Self(value);
        let proj = crs.proj()?;
        proj.create_crs_to_crs_from_pj(&proj, None, None).map_err(crs.refused())?;
        let stated = crs.as_ref().split_once(':');
        let exact = |identifier: &Identifier| match stated {
            Some((authority, code)) if authority == identifier.auth_name && code == identifier.code => Ok(true),
            _ => identified(&proj, identifier).map_err(crs.failed()),
        };
        let canonical = proj.identifiers().map_err(crs.failed())?.into_iter().try_find(exact)?;
        Ok(canonical.map_or(crs, |identifier| Self(Cow::Owned(identifier.to_string()))))
    }
}

impl<'de> Deserialize<'de> for Crs {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where D: Deserializer<'de> {
        Self::try_from(Cow::deserialize(deserializer)?).map_err(de::Error::custom)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn identified(proj: &Proj, identifier: &Identifier) -> Result<bool, ProjError> {
    let candidates = match proj.identify(Some(&identifier.auth_name)) {
        Err(ProjError::Identify) => Ok(Vec::new()),
        result => result,
    }?;
    candidates.into_iter().filter(|(_, confidence)| *confidence == 100).try_find(|(candidate, _)| Ok(candidate.identifiers()?.contains(identifier))).map(|matched| matched.is_some())
}

fn rects([west, south, east, north]: [f64; 4]) -> impl Iterator<Item = Rect<f64>> {
    let edge = (west > east).then(half_turn);
    iter::once([west, edge.unwrap_or(east)]).chain(edge.map(|edge| [-edge, east])).map(move |[left, right]| Rect::new(coord! { x: left, y: south }, coord! { x: right, y: north }))
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use projection::{Factors, GridUnits, Projection, Transformation};
