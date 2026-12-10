use criterion::Throughput;
use criterion::measurement::{Measurement, ValueFormatter};

use crate::{RusageCounters, must};

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug, Default, Clone, Copy)]
pub struct InstructionMeasurement;

impl Measurement for InstructionMeasurement {
    type Intermediate = RusageCounters;
    type Value = u64;

    fn start(&self) -> Self::Intermediate { must(RusageCounters::capture()) }

    fn end(&self, i: Self::Intermediate) -> Self::Value { must(must(RusageCounters::capture()).delta_since(i)).instructions.get() }

    fn add(&self, v1: &Self::Value, v2: &Self::Value) -> Self::Value { v1 + v2 }

    fn zero(&self) -> Self::Value { 0 }

    #[expect(clippy::cast_precision_loss, reason = "Criterion's Measurement interface requires f64 while hardware counters are u64")]
    fn to_f64(&self, value: &Self::Value) -> f64 { *value as f64 }

    fn formatter(&self) -> &dyn ValueFormatter { self }
}

impl ValueFormatter for InstructionMeasurement {
    fn scale_values(&self, _typical_value: f64, _values: &mut [f64]) -> &'static str { "instructions" }

    #[expect(clippy::cast_precision_loss, reason = "Criterion represents throughput and counter samples as f64")]
    fn scale_throughputs(&self, _typical_value: f64, throughput: &Throughput, values: &mut [f64]) -> &'static str {
        let (quantity, unit) = match *throughput {
            Throughput::Bits(bits) => (bits, "bits/instruction"),
            Throughput::Bytes(bytes) | Throughput::BytesDecimal(bytes) => (bytes, "bytes/instruction"),
            Throughput::Elements(elements) | Throughput::ElementsAndBytes { elements, .. } => (elements, "elements/instruction"),
        };
        for value in values {
            *value = quantity as f64 / *value;
        }
        unit
    }

    fn scale_for_machines(&self, _values: &mut [f64]) -> &'static str { "instructions" }
}
