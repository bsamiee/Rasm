use core::num::NonZero;

use approx::assert_abs_diff_eq;
use nalgebra::DMatrix;
use rasm_numerical_analysis::regression::polynomial::fit;
use rasm_numerical_analysis::regression::{Loss, Options};
use rasm_numerical_analysis::roots::SearchControl;
use rstest::rstest;
use typed_floats::as_const;

use crate::{Failure, observations};

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::squared_mean(Loss::Squared, 21.6, 1.0e-12)]
#[case::huber(Loss::Huber(as_const!(StrictlyPositiveFinite, 1.0)), 2.25, 1.0e-5)]
#[case::soft_l1(Loss::SoftL1(as_const!(StrictlyPositiveFinite, 1.0)), 2.258_184, 1.0e-5)]
#[case::cauchy(Loss::Cauchy(as_const!(StrictlyPositiveFinite, 1.0)), 2.002_551, 1.0e-5)]
#[case::arctan(Loss::Arctan(as_const!(StrictlyPositiveFinite, 1.0)), 2.000_000_266, 1.0e-5)]
fn location_fit_solves_contaminated_score_equation(#[case] loss: Loss, #[case] expected: f64, #[case] tolerance: f64) -> Result<(), Failure> {
    let obs = observations(&[0.0, 1.0, 2.0, 3.0, 4.0], &[2.0, 2.0, 2.0, 2.0, 100.0], None)?;
    let (_, estimate) = fit(&obs, DMatrix::from_element(1, 1, 0), Options { loss, iterations: const { NonZero::new(200).unwrap() }, .. }, SearchControl::default())?;
    assert_abs_diff_eq!(estimate.parameters[(0, 0)], expected, epsilon = tolerance);
    Ok(())
}
