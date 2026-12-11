#![feature(default_field_values)]

use std::collections::BTreeMap;
use std::process::ExitCode;

use clap::{Parser, ValueEnum};
use futures::{StreamExt as _, stream};
use rasm_console::OutputError;
use rasm_telemetry::process::Program;
use serde::ser::{Error as _, SerializeMap as _};
use serde::{Serialize, Serializer};
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, ValueEnum)]
enum Scenario {
    Rows,
    Nested,
    Tuple,
    Nonfinite,
    Columns,
    Partial,
    ItemFailure,
    Held,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments {
    #[arg(value_enum)]
    scenario: Scenario,
    #[arg(long, default_value_t = 1)]
    count: usize,
    #[arg(long, default_value = "oak")]
    text: String,
}

#[derive(Serialize)]
struct Detail {
    height: u32,
    units: &'static str,
}

#[derive(Serialize)]
enum State {
    Ready { code: u32 },
}

#[derive(Serialize)]
struct Nested {
    title: &'static str,
    dimension: Detail,
    absent: Option<String>,
    state: State,
    labels: BTreeMap<&'static str, &'static str>,
}

struct Partial;

impl Serialize for Partial {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        let mut map = serializer.serialize_map(Some(2))?;
        map.serialize_entry("discard", &17)?;
        Err(S::Error::custom("fixture deliberately refused the rest of the row"))
    }
}

#[derive(Serialize)]
#[serde(untagged)]
enum Row {
    Named { id: usize, label: String },
    Nested(Nested),
    Tuple((u32, &'static str)),
    Float { nan: f64, positive: f64, negative: f64 },
    Map(BTreeMap<&'static str, Option<&'static str>>),
    Partial(Partial),
}

impl Row {
    fn named(id: usize, text: &str) -> Self { Self::Named { id, label: text.to_owned() } }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Output(#[from] OutputError),
    #[error("fixture item refused")]
    Item,
}

impl From<Failure> for sysexits::ExitCode {
    fn from(value: Failure) -> Self {
        match value {
            Failure::Output(error) => error.into(),
            Failure::Item => Self::DataErr,
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_console::run(
        Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        Identity::new(),
        |_| Builder::new_current_thread(),
        async |invocation| {
            let Arguments { scenario, count, text } = invocation.args;
            let rows = match scenario {
                Scenario::Rows | Scenario::Held => Vec::from_fn(count, |id| Ok(Row::named(id, &text))),
                Scenario::Nested => vec![Ok(Row::Nested(Nested {
                    title: "梁",
                    dimension: Detail { height: 42, units: "mm" },
                    absent: None,
                    state: State::Ready { code: 7 },
                    labels: BTreeMap::from([("zone", "🟢")]),
                }))],
                Scenario::Tuple => vec![Ok(Row::Tuple((2, "beam"))), Ok(Row::Tuple((19, "post")))],
                Scenario::Nonfinite => vec![Ok(Row::Float { nan: f64::NAN, positive: f64::INFINITY, negative: f64::NEG_INFINITY })],
                Scenario::Columns => [
                    BTreeMap::from([("id", Some("first"))]),
                    BTreeMap::from([("id", Some("second")), ("extra", None)]),
                    BTreeMap::from([("id", Some("rejected")), ("extra", Some("present"))]),
                    BTreeMap::from([("id", Some("last"))]),
                ]
                .into_iter()
                .map(|values| Ok(Row::Map(values)))
                .collect(),
                Scenario::Partial => vec![Ok(Row::named(1, "before")), Ok(Row::Partial(Partial)), Ok(Row::named(3, "after"))],
                Scenario::ItemFailure => vec![Ok(Row::named(1, "before")), Err(Failure::Item), Ok(Row::named(3, "after"))],
            };
            Ok(stream::iter(rows).chain(stream::pending().take(usize::from(matches!(scenario, Scenario::Held)))))
        },
    )
}
