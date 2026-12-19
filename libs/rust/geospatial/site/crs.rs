use core::iter;
use std::borrow::Cow;
use std::path::{Path, PathBuf};

use geo_types::{Rect, coord};
use proj::wkt::WktVersion;
use proj::{Area, Identifier, Proj, ProjCreateError, ProjError};
use serde::{Deserialize, Deserializer, Serialize, de};

use crate::location::half_turn;
use crate::{Position, SiteError};

mod projection;
pub use projection::{Factors, GridUnits, Projection, Transformation};

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
pub enum Operation {
    #[display("{_0}")]
    Crs(Crs),
    #[display("transformation from {} to {}", _0[0], _0[1])]
    Transformation([Crs; 2]),
    #[display("resource directory {}", _0.display())]
    Search(PathBuf),
}

// --- [MODELS] --------------------------------------------------------------------------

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

    pub fn projection(&self, context: Context<'_>) -> Result<Projection, SiteError> { Projection::new(self.clone(), context) }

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

    fn proj(&self) -> Result<Proj, SiteError> { Proj::new(self.as_ref()).map_err(self.refused()) }

    fn refused(&self) -> impl Fn(ProjCreateError) -> SiteError + Copy { move |source| SiteError::Create { operation: Operation::Crs(self.clone()), source } }

    fn failed(&self) -> impl Fn(ProjError) -> SiteError { move |source| SiteError::Proj { operation: Operation::Crs(self.clone()), source } }
}

impl<'de> Deserialize<'de> for Crs {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where D: Deserializer<'de> {
        Self::try_from(Cow::deserialize(deserializer)?).map_err(de::Error::custom)
    }
}

impl TryFrom<Cow<'static, str>> for Crs {
    type Error = SiteError;

    fn try_from(value: Cow<'static, str>) -> Result<Self, SiteError> {
        let crs = Self(value);
        let proj = crs.proj()?;
        proj.create_crs_to_crs_from_pj(&proj, None, None).map_err(crs.refused())?;
        let stated = crs.as_ref().split_once(':');
        let exact = |identifier: &Identifier| -> Result<bool, SiteError> {
            let contains = |(candidate, confidence): &(Proj, i32)| Ok::<_, SiteError>(*confidence == 100 && candidate.identifiers().map_err(crs.failed())?.contains(identifier));
            let identified = || match proj.identify(Some(&identifier.auth_name)) {
                Err(ProjError::Identify) => Ok::<_, SiteError>(false),
                candidates => Ok(candidates.map_err(crs.failed())?.into_iter().try_find(contains)?.is_some()),
            };
            Ok(stated == Some((identifier.auth_name.as_str(), identifier.code.as_str())) || identified()?)
        };
        let canonical = proj.identifiers().map_err(crs.failed())?.into_iter().try_find(exact)?;
        Ok(canonical.map_or(crs, |identifier| Self(Cow::Owned(identifier.to_string()))))
    }
}

fn rects([west, south, east, north]: [f64; 4]) -> impl Iterator<Item = Rect<f64>> {
    let span = |left: f64, right: f64| Rect::new(coord! { x: left, y: south }, coord! { x: right, y: north });
    let antimeridian = (west > east).then(half_turn);
    iter::once(span(west, antimeridian.unwrap_or(east))).chain(antimeridian.map(|edge| span(-edge, east)))
}
