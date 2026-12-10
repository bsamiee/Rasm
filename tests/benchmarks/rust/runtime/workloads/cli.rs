use core::fmt::Write as _;
use std::collections::BTreeMap;

use camino::Utf8PathBuf;
use clap::{Parser, Subcommand, ValueEnum};
use criterion::Throughput;
use rasm_cli::{Augmented, Layers, decoded};
use serde::Deserialize;
use tempfile::TempDir;
use tokio::runtime::{Builder, Runtime};

use super::{AllocationGate, Case, Id, Outcome, Regime, Suite, fingerprint, invariant};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Hash, ValueEnum)]
enum Format {
    Pdf,
    Svg,
}

#[derive(Debug, Hash, Subcommand)]
enum Deliverable {
    Drawings {
        #[arg(long, value_enum)]
        format: Format,
        #[arg(long, required = true)]
        include: Vec<String>,
        #[arg(long)]
        define: Vec<String>,
    },
    Schedule {
        #[arg(long)]
        table: String,
    },
}

#[derive(Debug, Hash, Subcommand)]
enum Task {
    Export {
        #[command(subcommand)]
        deliverable: Deliverable,
    },
    Inspect {
        #[arg(long)]
        document: String,
    },
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Hash, Parser)]
#[command(name = "delivery")]
struct Arguments {
    #[arg(long, env = "RASM_BENCH_RUNTIME_WORKERS", global = true, default_value_t = 4)]
    workers: u32,
    #[arg(long, env = "RASM_BENCH_RUNTIME_PROJECT", global = true, default_value = "delivery")]
    project: String,
    #[command(subcommand)]
    task: Task,
}

#[derive(Debug, Deserialize, Hash)]
struct Resources {
    workers: u64,
    memory_mib: u64,
}

#[derive(Debug, Deserialize, Hash)]
struct Job {
    path: String,
    resources: Resources,
    formats: Vec<String>,
}

#[derive(Debug, Deserialize, Hash)]
struct Settings {
    project: String,
    jobs: BTreeMap<String, Job>,
}

struct Layered {
    runtime: Runtime,
    _folder: TempDir,
    paths: Vec<Utf8PathBuf>,
}

impl Layered {
    fn new(jobs: u64, layers: u64, stride: u64) -> Outcome<(Self, u64)> {
        let folder = TempDir::new_in(env!("CARGO_MANIFEST_DIR"))?;
        let mut base = String::from("project = 'station'\n");
        for index in 0..jobs {
            writeln!(base, "[jobs.job_{index}]\npath = 'drawings/sheet-{index}.svg'\nformats = ['svg']\n[jobs.job_{index}.resources]\nworkers = 2\nmemory_mib = {}", 256 + index)?;
        }
        let files = core::iter::once(Ok(base)).chain((1..layers).map(|layer| -> Outcome<String> {
            let mut text = String::new();
            for index in (0..jobs).filter(|index| (index + layer) % stride == 0) {
                writeln!(text, "[jobs.job_{index}]\nformats = ['pdf', 'svg']\n[jobs.job_{index}.resources]\nworkers = {}", 2 + layer)?;
            }
            Ok(text)
        }));
        let paths = files
            .enumerate()
            .map(|(index, text)| {
                let path = Utf8PathBuf::from_path_buf(folder.path().join(format!("layer-{index}.toml"))).map_err(|_| invariant("benchmark fixture directory is not UTF-8"))?;
                fs_err::write(&path, text?)?;
                Ok(path)
            })
            .collect::<Outcome<Vec<_>>>()?;
        let expected = Settings {
            project: "station".to_owned(),
            jobs: (0..jobs)
                .map(|index| {
                    let latest = (1..layers).rev().find(|layer| (index + layer) % stride == 0);
                    (
                        format!("job_{index}"),
                        Job {
                            path: format!("drawings/sheet-{index}.svg"),
                            resources: Resources { workers: 2 + latest.unwrap_or_default(), memory_mib: 256 + index },
                            formats: latest.map_or_else(|| vec!["svg".to_owned()], |_| vec!["pdf".to_owned(), "svg".to_owned()]),
                        },
                    )
                })
                .collect(),
        };
        Ok((Self { runtime: Builder::new_current_thread().enable_all().build()?, _folder: folder, paths }, fingerprint(&expected)))
    }

    fn load(&self) -> Outcome<Settings> {
        self.runtime.block_on(decoded::<Settings>(self.paths.clone())).map(|(settings, _)| settings).map_err(|failures| std::io::Error::other(failures.first().to_string()).into())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn argv(count: u64, regime: Regime) -> (Vec<String>, u64) {
    let hard = regime == Regime::Hard;
    let settings = (0..if hard { 8 } else { 2 }).map(|index| Utf8PathBuf::from(format!("settings/layer-{index}.toml"))).collect::<Vec<_>>();
    let sheets = (0..count).map(|index| if hard { format!("drawings/駅/section-{index}.svg") } else { format!("drawings/section-{index}.svg") }).collect::<Vec<_>>();
    let definitions = (0..count).map(|index| if hard { format!("label_{index}=北: elevation {index}") } else { format!("label_{index}=level-{index}") }).collect::<Vec<_>>();
    let arguments = core::iter::once("delivery".to_owned())
        .chain(settings.iter().flat_map(|path| ["--settings".to_owned(), path.to_string()]))
        .chain(["export", "drawings", "--workers", "8", "--project", "station", "--format", if hard { "pdf" } else { "svg" }].map(str::to_owned))
        .chain(sheets.iter().flat_map(|sheet| ["--include".to_owned(), sheet.clone()]))
        .chain(definitions.iter().flat_map(|definition| ["--define".to_owned(), definition.clone()]))
        .collect();
    let expected = Arguments {
        workers: 8,
        project: "station".to_owned(),
        task: Task::Export { deliverable: Deliverable::Drawings { format: if hard { Format::Pdf } else { Format::Svg }, include: sheets, define: definitions } },
    };
    (arguments, fingerprint(&(&settings, &expected)))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> Vec<Case> {
    [("easy-8", 8, Regime::Easy), ("easy-128", 128, Regime::Easy), ("hard-8", 8, Regime::Hard), ("hard-128", 128, Regime::Hard)]
        .into_iter()
        .flat_map(|(scale, count, regime)| {
            let (layers, stride) = match regime {
                Regime::Easy => (2, 4),
                Regime::Hard => (8, 2),
            };
            [
                Case::new(
                    Id { suite: Suite::Cli, name: "augmented-subcommand", scale, throughput: Throughput::Elements(count), allocation: AllocationGate::Balanced },
                    move || Ok(argv(count, regime)),
                    |arguments| Ok(Augmented::<Layers, Arguments>::try_parse_from(arguments)?),
                    |parsed| Ok(fingerprint(&(&parsed.options.settings, &parsed.args))),
                ),
                Case::new(
                    Id { suite: Suite::Cli, name: "layered-settings", scale, throughput: Throughput::Elements(count), allocation: AllocationGate::Balanced },
                    move || Layered::new(count, layers, stride),
                    Layered::load,
                    |settings| Ok(fingerprint(settings)),
                ),
            ]
        })
        .collect()
}
