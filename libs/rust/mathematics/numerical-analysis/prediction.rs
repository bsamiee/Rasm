use core::range::RangeInclusive;

use itertools::izip;
use nalgebra::DVector;
use rasm_stats::OpenUnitInterval;
use statrs::distribution::StudentsTError;

use crate::AnalysisError;
use crate::errors::Input;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Band {
    Confidence,
    Prediction,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Prediction<T> {
    pub mut(crate) mean: DVector<T>,
    pub mut(crate) variance: DVector<T>,
    pub mut(crate) noise: DVector<T>,
    pub freedom: f64,
}

impl<T> Prediction<T> {
    pub fn new(mean: DVector<T>, variance: DVector<T>, noise: DVector<T>, freedom: f64) -> Result<Self, AnalysisError> {
        Input::Variance.expects(mean.len(), variance.len())?;
        Input::Noise.expects(mean.len(), noise.len())?;
        Ok(Self { mean, variance, noise, freedom })
    }
}

impl Prediction<f64> {
    pub fn bands(&self, level: OpenUnitInterval, band: Band) -> Result<Vec<RangeInclusive<f64>>, StudentsTError> {
        let critical = level.critical_value(self.freedom)?;
        Ok(izip!(self.mean.iter(), self.variance.iter(), self.noise.iter())
            .map(|(&mean, &variance, &noise)| {
                let half = critical
                    * match band {
                        Band::Confidence => variance.sqrt(),
                        Band::Prediction if variance >= 0.0 && noise >= 0.0 => variance.sqrt().hypot(noise.sqrt()),
                        Band::Prediction => (variance + noise).sqrt(),
                    };
                RangeInclusive { start: mean - half, last: mean + half }
            })
            .collect())
    }
}
