use core::any::{TypeId, type_name_of_val};
use core::fmt;
use core::hint::black_box;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SINGLE_FIELDS]

#[derive(Debug)]
struct FrameCount {
    frames: u32,
}

//~v needless_struct replace `Label` with its field type `String`
struct Label {
    text: String,
}

struct PackageTag {
    tag: u16,
}

struct Registration {
    index: i128,
}

struct Secret {
    text: String,
}

impl fmt::Debug for Secret {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result { out.write_str("[redacted]") }
}

// --- [MULTIPLE_FIELDS]

#[derive(Clone)]
struct Copied {
    left: u8,
    right: u8,
}

struct Flagged {
    ready: bool,
    count: u32,
}

#[repr(C)]
struct Header {
    tag: u8,
    size: u32,
}

#[derive(Debug)]
struct Interval {
    start: u32,
    end: u32,
}

struct Measured {
    width: u32,
    height: u32,
}

impl Measured {
    const fn area(&self) -> u32 { self.width * self.height }
}

struct Pair(u32, u32);

struct Point {
    x: i32,
    y: i32,
}

struct Settings {
    retries: u8,
    verbose: bool,
}

#[derive(Debug)]
pub struct Span {
    pub label: String,
    pub size: u32,
}

macro_rules! record {
    ($name:ident) => {
        struct $name {
            low: u32,
            high: u32,
        }
    };
}

record!(Bounds);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SINGLE_FIELDS]

fn label(text: &str) -> usize {
    let Label { text } = Label { text: text.to_owned() };
    text.len()
}

fn nominal(tag: u16) -> (&'static str, u16) {
    let package = PackageTag { tag };
    let name = type_name_of_val(&package);
    let PackageTag { tag } = package;
    (name, tag)
}

fn registered(index: i128) -> i128 {
    let Registration { index } = Registration { index };
    index
}

fn reported(frames: u32) -> (String, u32) {
    let count = FrameCount { frames };
    let reported = format!("{count:?}");
    let FrameCount { frames } = count;
    (reported, frames)
}

fn secret(text: &str) {
    let hidden = Secret { text: text.to_owned() };
    black_box(format!("{hidden:?}"));
    let Secret { text } = hidden;
    black_box(text);
}

// --- [MULTIPLE_FIELDS]

fn bounds(low: u32, high: u32) -> u32 {
    let Bounds { low, high } = Bounds { low, high };
    high - low
}

fn copied(left: u8, right: u8) -> u8 {
    let Copied { left, right } = Copied { left, right }.clone();
    left ^ right
}

fn flagged(ready: bool, count: u32) -> u32 {
    let Flagged { ready, count } = Flagged { ready, count };
    count + u32::from(ready)
}

fn header(tag: u8, size: u32) -> u32 {
    let Header { tag, size } = Header { tag, size };
    u32::from(tag) + size
}

fn interval(start: u32, end: u32) -> u32 {
    let Interval { start, end } = black_box(Interval { start, end });
    end - start
}

fn pair(left: u32, right: u32) -> u32 {
    let Pair(left, right) = Pair(left, right);
    left + right
}

fn point(x: i32, y: i32) -> i32 {
    let point = Point { x, y };
    point.x + point.y
}

fn settings(retries: u8) -> u8 {
    let base = Settings { retries, verbose: false };
    let Settings { retries, verbose } = Settings { verbose: true, ..base };
    retries + u8::from(verbose)
}

fn span(label: &str, size: u32) -> usize {
    let Span { label, size } = Span { label: label.to_owned(), size };
    label.len() + usize::from(size == 0)
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    black_box(&(interval(1, 2), label("a"), point(3, 4), Measured { width: 5, height: 6 }.area(), copied(7, 8), settings(11), header(12, 13), pair(14, 15), flagged(true, 18)));
    black_box(format!("{:?}", Interval { start: 16, end: 17 }));
    black_box(&(span("a", 2), bounds(3, 4), reported(12), nominal(98)));
    black_box((registered(23), TypeId::of::<Registration>()));
    secret("private");
}
