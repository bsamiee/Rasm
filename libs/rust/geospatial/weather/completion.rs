use core::f64::consts::PI;
use core::iter;
use core::num::NonZero;
use core::range::Range;

use gauss_quad::GaussLegendre;
use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_site::Place;
use rasm_site::solar::events::samples;
use rasm_site::solar::{Sun, lapsed};
use solar_positioning::{PreparedPositions, SolarPosition};
use uom::ConstZero as _;
use uom::si::action::planck_constant;
use uom::si::f64::{Action, HeatCapacity, HeatFluxDensity, Length, Velocity};
use uom::si::heat_capacity::boltzmann_constant;
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::ratio::ratio;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;
use uom::si::velocity::speed_of_light_in_vacuum;
use uom::si::{ISQ, Quantity, SI};
use uom::typenum::{N3, N4, P1, P2, P3, P4, Z0};

use crate::comfort::{dew_point, relative_humidity};
use crate::series::length;
use crate::{Hour, Hours, WeatherError};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WEATHER_ADJUSTMENTS]

impl Hours<Sun> {
    pub fn completed(&self) -> Result<Self, WeatherError> {
        fn irradiance(hour: &Hour, site: &Sun) -> Result<[Option<HeatFluxDensity>; 2], WeatherError> {
            let available = [hour.direct_irradiance, hour.diffuse_irradiance];
            match (hour.global_irradiance, available) {
                (None, _) | (Some(_), [Some(_), Some(_)]) => Ok(available),
                (Some(global), missing) => {
                    let (prepared, solar) = position(site, hour.interval)?;
                    let cosine = cos_zenith(&solar);
                    let arriving = extraterrestrial(&prepared);
                    let normal = |horizontal: HeatFluxDensity| match cosine {
                        positive if positive > 0.0 => (horizontal / positive).min(arriving),
                        _ => HeatFluxDensity::ZERO,
                    };
                    let [direct, diffuse] = match missing {
                        [Some(direct), None] => [direct, (global - direct * cosine).max(HeatFluxDensity::ZERO)],
                        [None, Some(diffuse)] => [normal((global - diffuse).max(HeatFluxDensity::ZERO)), diffuse],
                        [None, None] => {
                            let clearness = match arriving * cosine {
                                positive if positive > HeatFluxDensity::ZERO => (global / positive).get::<ratio>(),
                                _ => 0.0,
                            };
                            let fraction = match clearness {
                                ..=0.22 => 0.09_f64.mul_add(-clearness, 1.0),
                                ..=0.8 => 12.336_f64.mul_add(clearness, -16.638).mul_add(clearness, 4.388).mul_add(clearness, -0.1604).mul_add(clearness, 0.9511),
                                _ => 0.165,
                            };
                            let diffuse = global * fraction;
                            [normal(global - diffuse), diffuse]
                        }
                        [Some(direct), Some(diffuse)] => [direct, diffuse],
                    };
                    Ok([Some(direct), Some(diffuse)])
                }
            }
        }

        let missing = |hour: &Hour| hour.extraterrestrial_horizontal.is_none() || hour.extraterrestrial_normal.is_none();
        let lacking = self.records.iter().positions(missing).collect_vec();
        let mut incoming = vec![[HeatFluxDensity::ZERO; 2]; lacking.len()];
        samples(&self.site, lacking.iter().map(|&index| self.records[index].interval), &GaussLegendre::new(const { NonZero::new(3).unwrap() }))?.try_for_each(|entry| {
            let (member, prepared, position, duration) = entry?;
            let arriving = extraterrestrial(&prepared) * (duration.get::<second>() / length(self.records[lacking[member]].interval).as_secs_f64());
            let [on_horizontal, on_normal] = &mut incoming[member];
            *on_horizontal += arriving * cos_zenith(&position);
            *on_normal += arriving;
            Ok::<_, rasm_site::SiteError>(())
        })?;

        let mut incoming = iter::zip(lacking, incoming).peekable();
        let records = self
            .records
            .iter()
            .enumerate()
            .map(|(index, hour)| {
                let incident = incoming.next_if(|&(member, _)| member == index).map(|(_, flux)| flux);
                let relative_humidity = hour.relative_humidity.or_else(|| hour.dry_bulb.zip(hour.dew_point).map(|(dry_bulb, dew_point)| relative_humidity(dry_bulb, dew_point)));
                let dew_point = match (hour.dew_point, hour.dry_bulb, relative_humidity) {
                    (None, Some(dry_bulb), Some(humidity)) => dew_point(dry_bulb, humidity)?,
                    (stated, ..) => stated,
                };
                let infrared = hour.infrared.or_else(|| {
                    let tenths = hour.opaque_sky_cover.or(hour.total_sky_cover)?.get::<ratio>() * 10.0;
                    let clear = 0.764_f64.mul_add((dew_point?.get::<kelvin>() / 273.0).ln(), 0.787);
                    let emissivity = clear * 0.000_28_f64.mul_add(tenths, -0.0035).mul_add(tenths, 0.0224).mul_add(tenths, 1.0);
                    Some(stefan_boltzmann() * hour.dry_bulb?.powi(P4::new()) * emissivity)
                });
                let [direct_irradiance, diffuse_irradiance] = irradiance(hour, &self.site)?;
                Ok(Hour {
                    dew_point,
                    relative_humidity,
                    extraterrestrial_horizontal: hour.extraterrestrial_horizontal.or(incident.map(|[on_horizontal, _]| on_horizontal)),
                    extraterrestrial_normal: hour.extraterrestrial_normal.or(incident.map(|[_, on_normal]| on_normal)),
                    infrared,
                    direct_irradiance,
                    diffuse_irradiance,
                    ..hour.clone()
                })
            })
            .collect::<Result<Vec<_>, WeatherError>>()?;
        Ok(Self { site: self.site.clone(), records })
    }
}

impl<S: AsRef<Place> + Clone> Hours<S> {
    pub fn elevated(&self, surface: Length) -> Result<Self, WeatherError> {
        let rise = *self.site.as_ref().elevation - surface;
        let records = self
            .records
            .iter()
            .map(|hour| {
                let lifted = hour.dry_bulb.map(|air| lapsed(air, rise));
                let dry_bulb = lifted.map(|(air, _)| air);
                let dew_point = match (dry_bulb, hour.relative_humidity) {
                    (Some(air), Some(humidity)) => dew_point(air, humidity)?,
                    (None | Some(_), _) => hour.dew_point,
                };
                let pressure = hour.pressure.map(|stated| lifted.map_or(stated, |(_, scale)| stated * scale));
                Ok(Hour { dry_bulb, dew_point, pressure, ..hour.clone() })
            })
            .collect::<Result<Vec<_>, WeatherError>>()?;
        Ok(Self { site: self.site.clone(), records })
    }
}

// --- [RADIATION]

pub(crate) fn position(sun: &Sun, interval: Range<Timestamp>) -> Result<(PreparedPositions, SolarPosition), WeatherError> {
    rasm_site::solar::at(interval, 0.5).and_then(|at| sun.position(at)).map_err(WeatherError::Site)
}

pub(crate) fn cos_zenith(solar: &SolarPosition) -> f64 { solar.elevation_angle().to_radians().sin().max(0.0) }

pub(crate) fn extraterrestrial(prepared: &PreparedPositions) -> HeatFluxDensity {
    const SOLAR_CONSTANT: f64 = 1367.0;
    HeatFluxDensity::new::<watt_per_square_meter>(prepared.earth_radius_vector().map_or(SOLAR_CONSTANT, |distance| SOLAR_CONSTANT / distance.powi(2)))
}

pub(crate) fn stefan_boltzmann() -> Quantity<ISQ<Z0, P1, N3, Z0, N4, Z0, Z0>, SI<f64>, f64> {
    let (boltzmann, planck, light) = (HeatCapacity::new::<boltzmann_constant>(1.0), Action::new::<planck_constant>(1.0), Velocity::new::<speed_of_light_in_vacuum>(1.0));
    boltzmann.powi(P4::new()) / (planck.powi(P3::new()) * light.powi(P2::new())) * (2.0 * PI.powi(5) / 15.0)
}
