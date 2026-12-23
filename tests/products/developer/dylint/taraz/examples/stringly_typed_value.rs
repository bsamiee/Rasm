#![feature(deref_patterns)]
#![cfg_attr(dylint_lib = "taraz", allow(discarded_error, statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use core::ops::Deref;
use std::collections::BTreeMap;
use std::io::{self, BufRead};

use xot::{NameId, NamespaceId, PrefixId, Xot};

// --- [VALUES] --------------------------------------------------------------------------

const DONE: &str = "done";

const PAUSE: &str = "pause";

const VISUALIZATION: &str = "http://www.buildingsmart-tech.org/bcf/visinfo/2";

// --- [TYPES] ---------------------------------------------------------------------------

trait Severity {
    fn base(&self) -> usize;

    //~v stringly_typed_value
    fn weight(&self, level: &str) -> usize {
        if level == "warn" {
            self.base().strict_mul(2)
        } else if level == "info" {
            self.base()
        } else {
            0
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum Color {
    Red,
    Blue,
}

#[derive(Debug)]
struct Job {
    kind: String, //~ stringly_typed_value
    name: String,
}

impl Severity for Job {
    fn base(&self) -> usize { self.name.len() }
}

#[derive(Debug)]
pub struct Request {
    pub kind: String, //~ stringly_typed_value
}

#[derive(Debug)]
struct Step {
    state: &'static str, //~ stringly_typed_value
    label: &'static str,
}

impl Severity for Step {
    fn base(&self) -> usize { self.label.len() }
}

struct Trimmed(String);

impl Deref for Trimmed {
    type Target = str;

    fn deref(&self) -> &str { self.0.trim() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WORKFLOWS]

fn run(job: &Job) -> usize {
    match &job.kind {
        "build" => build(job),
        "test" => test(job),
        _ => 0,
    }
}

const fn build(job: &Job) -> usize { job.name.len() }

const fn test(job: &Job) -> usize { job.name.len().strict_add(1) }

fn named(job: &Job) -> bool { job.name == "lints" }

fn finished(steps: &[Step]) -> usize { steps.iter().filter(|step| step.state == DONE).count() }

fn labels(steps: &[Step]) -> Vec<&'static str> { steps.iter().map(|step| step.label).collect() }

const fn steps() -> [Step; 2] { [Step { state: "pending", label: "fetch" }, Step { state: DONE, label: "unpack" }] }

// --- [INPUT_DISPATCH]

fn dispatched(input: &str) -> usize {
    match &command(input) {
        "start" => input.len(),
        "stop" | "halt" => input.len().strict_mul(2),
        _ => 0,
    }
}

fn listed(input: &str) -> bool { ["yes", "on"].contains(&command(input).as_str()) }

fn command(input: &str) -> String { input.trim().to_lowercase() }

fn trimmed(mode: &Trimmed) -> u32 {
    match &**mode {
        "run" => 1,
        "stop" => 2,
        _ => 3,
    }
}

fn flag(text: &str) -> bool {
    match text {
        "yes" => true,
        "no" => false,
        _ => false,
    }
}

fn answered(input: &mut dyn BufRead) -> bool {
    let mut answer = String::from("n");
    input.read_line(&mut answer).unwrap_or_default();
    answer.trim() == "y"
}

fn format_of(request: &Request) -> u32 {
    if request.kind == "json" {
        1
    } else if request.kind == "text" {
        2
    } else {
        3
    }
}

fn mode(input: &str) -> usize {
    let mode = "fast"; //~ stringly_typed_value
    match mode {
        "fast" => input.len(),
        "slow" => input.len().strict_mul(2),
        PAUSE => input.len().strict_add(1),
        _ => 0,
    }
}

//~v stringly_typed_value
fn speed(mode: &str) -> u32 {
    match mode {
        "fast" => 1,
        "slow" => 2,
        _ => 3,
    }
}

// --- [COLORS]

fn chained(text: &str) -> Color {
    if text == "red" {
        Color::Red
    } else if text == "blue" {
        Color::Blue
    } else {
        Color::Red
    }
}

fn parsed(text: &str) -> Option<Color> {
    match text {
        "red" => Some(Color::Red),
        "blue" => Some(Color::Blue),
        _ => None,
    }
}

fn returned(text: &str) -> Option<Color> {
    match text {
        "red" => return Some(Color::Red),
        "blue" => return Some(Color::Blue),
        _ => {}
    }
    None
}

// --- [TEXT_COLLECTIONS]

fn counted<'word>(words: &[&'word str]) -> BTreeMap<&'word str, usize> {
    words.iter().fold(BTreeMap::new(), |mut counts, &word| {
        counts.entry(word).and_modify(|count| *count = count.strict_add(1)).or_insert(1);
        counts
    })
}

fn tallied(words: &[&str]) -> usize {
    let mut tally = BTreeMap::new(); //~ stringly_typed_value
    tally.insert("ok", words.len());
    tally.insert("err", 0);
    tally.get("ok").copied().unwrap_or_default().strict_add(tally["err"])
}

// --- [SEVERITY]

//~v stringly_typed_value
fn leveled(level: &str, text: &str) -> usize {
    if level == "warn" {
        text.len()
    } else if level == "info" {
        text.len().strict_mul(2)
    } else {
        0
    }
}

fn logged(level: &str, text: &str) -> String { if level == "warn" { text.to_uppercase() } else { text.to_owned() } } //~ stringly_typed_value

// --- [XML_NAMES]

fn element(xot: &Xot, name: NameId) -> bool { xot.local_name_str(name) == "VisualizationInfo" }

fn namespace(xot: &Xot, namespace: NamespaceId) -> bool { xot.namespace_str(namespace) == VISUALIZATION } //~ stringly_typed_value NamespaceId

fn prefix(xot: &Xot, prefix: PrefixId) -> bool { xot.prefix_str(prefix) == "bcf" } //~ stringly_typed_value PrefixId

fn recorded(xot: &Xot, prefix: PrefixId) -> bool { label_after_read(xot, prefix) == "Recorded" }

fn label_after_read(xot: &Xot, prefix: PrefixId) -> &'static str {
    black_box(xot.prefix_str(prefix));
    "Recorded"
}

fn uri(xot: &Xot, name: NameId) -> bool { Xot::uri_str(xot, name) == VISUALIZATION } //~ stringly_typed_value namespace_for_name

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let input = black_box("build").to_owned();
    let job = Job { kind: input.clone(), name: input.clone() };
    black_box(&(
        run(&job),
        finished(&steps()),
        labels(&steps()),
        logged("warn", &input),
        logged("info", &input),
        dispatched(&input),
        mode(&input),
        listed(&input),
        parsed(&input),
        chained(&input),
        named(&job),
        returned(&input),
        (leveled("warn", &input), (leveled as fn(&str, &str) -> usize)("info", &input)),
        (job.weight("warn"), job.weight("info"), steps()[0].weight("warn")),
        answered(&mut io::stdin().lock()),
        (PAUSE, build(&job), test(&job)),
        (tallied(&[&input]), counted(&[&input]).len()),
        (speed(&input), flag(&input), format_of(&Request { kind: input.clone() })),
        trimmed(&Trimmed(input.clone())),
    ));

    let mut xot = Xot::new();
    let scope = xot.add_namespace(VISUALIZATION);
    let first = xot.add_name_ns("VisualizationInfo", scope);
    let second = xot.add_name("VisualizationInfo");
    let short = xot.add_prefix("bcf");
    black_box((element(&xot, first), element(&xot, second), namespace(&xot, scope), uri(&xot, first), prefix(&xot, short), recorded(&xot, short)));
}
