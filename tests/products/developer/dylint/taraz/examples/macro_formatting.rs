#![cfg_attr(dylint_lib = "taraz", allow(debug_main_error, needless_import_rename, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use core::{fmt, write as put};
use std::format as render;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Reading {
    label: &'static str,
    count: u32,
}

impl Reading {
    fn to_string(&self) -> u32 { self.count }
}

impl fmt::Display for Reading {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result { write!(formatter, "{} {}", self.label, self.count) }
}

struct Formatter;

impl Formatter {
    fn write_fmt(&mut self, _: fmt::Arguments<'_>) -> bool { false }
}

enum Status {
    Ready,
    Waiting,
}

impl Status {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        black_box(());
        if black_box(true) {
            match self {
                Self::Ready => write!(formatter, "ready"),
                Self::Waiting => write!(formatter, "waiting"),
            }
        } else {
            formatter.write_str("status")
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERPOLATION]

//~vvvv display_format
//~vvv display_format
//~vv display_format
//~v display_format
fn displayed(value: &Reading) -> impl IntoIterator<Item = String> { [format!("{value}"), format!("{0}", value), format!("{}", value), render!("{value}"), ToString::to_string(value)] }

fn options(value: &Reading) -> impl IntoIterator<Item = String> { [format!("{value:>9}"), format!("{value:.2}"), format!("{value:?}"), format!("reading: {value}")] }

fn ordinary_text(value: &str, owned: &String) -> impl IntoIterator<Item = String> { [format!("{value}"), format!("{owned}"), format!("literal"), String::new()] }

//~vv display_format fix ["format!(\"{}\", 42_u32)", "42_u32.to_string()"]
//~v display_format fix ["format!(\"{}\", format_args!(\"{}\", 7_u8))", "format_args!(\"{}\", 7_u8).to_string()"]
fn literal_arguments() -> impl IntoIterator<Item = String> { [format!("{}", 42_u32), format!("{}", format_args!("{}", 7_u8))] }

//~v display_format fix ["format!(\"{count}\")", "count.to_string()"]
fn captured(count: u32) -> String { format!("{count}") }

fn temporary_owners() -> impl IntoIterator<Item = String> { [format!("{}", Box::new(1)), format!("{}", &Box::new(2)), format!("{}", format_args!("{}", Box::new(3)))] }

// --- [LITERAL_WRITES]

fn literals() -> impl fmt::Display {
    fmt::from_fn(|formatter| {
        //~v literal_write fix ["write!(formatter, \"plain\")", "formatter.write_str(\"plain\")"]
        write!(formatter, "plain")?;
        write!(formatter, "{{escaped}}\n")?; //~ literal_write
        write!(formatter, r#"raw "{{value}}""#)?; //~ literal_write
        writeln!(formatter, "row")?; //~ literal_write
        writeln!(formatter)?; //~ literal_write
        put!(formatter, "alias")?; //~ literal_write
        formatter.write_str("direct")
    })
}

fn shadowed() -> bool {
    macro_rules! format {
        ($($tokens:tt)*) => {
            7_u8
        };
    }
    macro_rules! write {
        ($($tokens:tt)*) => {
            true
        };
    }
    black_box(format!("{anything}"));
    write!(unrelated, "literal")
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> fmt::Result {
    let reading = Reading { label: "items", count: 3 };
    black_box((
        displayed(&reading),
        options(&reading),
        reading.to_string(),
        literals().to_string(),
        ordinary_text("text", &String::from("owned")),
        literal_arguments(),
        captured(5),
        temporary_owners(),
        shadowed(),
    ));
    black_box(write!(&mut Formatter, "literal"));
    let mut text = String::new();
    black_box((fmt::from_fn(|formatter| Status::Ready.fmt(formatter)).to_string(), fmt::from_fn(|formatter| Status::Waiting.fmt(formatter)).to_string()));
    fmt::Write::write_fmt(&mut text, format_args!("literal"))
}
