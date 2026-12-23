#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::ffi::{c_int, c_void};
use core::hint::black_box;
use core::num::NonZero;
use core::ptr::NonNull;
use std::sync::LazyLock;

use serde::{Serialize, Serializer};
use tokio::sync::watch;

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(any())]
#[cfg_attr(all(), cfg_attr(all(), path = "single_reader/esc\u{61}ped.rs"))]
mod escaped_reader;

mod geometry {

    // --- [TYPES] -----------------------------------------------------------------------

    pub(crate) struct Square {
        side: usize,
    }

    impl Square {
        pub(crate) const fn new(side: usize) -> Self { Self { side } }

        pub(crate) const fn side(&self) -> usize { self.side }
    }
}

mod launchd {

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(crate) fn halted(width: usize) -> usize { width.strict_sub(13) }

    pub(crate) fn listed(width: usize) -> usize { width.strict_add(11) }
}

#[cfg(any())]
#[path = r#"single_reader/raw.rs"#]
mod raw_reader;

mod shapes {

    // --- [VALUES] ----------------------------------------------------------------------

    const SIDES: usize = 4; //~ single_reader

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(crate) fn area(side: usize) -> usize { side.strict_mul(side).strict_add(1) } //~ single_reader

    pub(crate) fn perimeter(side: usize) -> usize { side.strict_mul(SIDES) }
}

#[path = "single_reader/shared.rs"]
mod shared;

mod systemd {

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(crate) fn halted(width: usize) -> usize { width.strict_div(19) }

    pub(crate) fn listed(width: usize) -> usize { width.strict_mul(17) }

    pub(crate) fn summed(width: usize) -> usize { width.strict_add(23) } //~ single_reader
}

// --- [VALUES] --------------------------------------------------------------------------

const DEPTH: usize = 2; //~ single_reader

const LIMIT: usize = 8; //~ single_reader

const SHARED: usize = 2;

const SIZE: usize = 2;

const WIDTH: usize = 4;

static BANNER: &str = "ports"; //~ single_reader

#[used]
static KEPT: u8 = 4;

static PORTS: LazyLock<Vec<u16>> = LazyLock::new(|| (1..=4).map(|step: u16| step.strict_mul(80)).collect()); //~ single_reader

const SEED: u8 = seed();

const STEPS: [fn() -> u8; 2] = [opened, closed];

// --- [TYPES] ---------------------------------------------------------------------------

trait Scale {
    const FACTOR: usize;

    fn scale(&self) -> usize;
}

struct Buffer<T> {
    items: Vec<T>,
}

impl<T> Buffer<T> {
    const ITEM: usize = size_of::<T>();

    fn bytes(&self) -> usize { self.items.len().strict_mul(Self::ITEM) }
}

struct Cursor {
    position: usize,
}

struct Grid {
    cells: [u8; WIDTH],
}

impl Scale for Grid {
    const FACTOR: usize = 5;

    fn scale(&self) -> usize { self.cells.len().strict_mul(Self::FACTOR) }
}

#[derive(Serialize)]
struct Report {
    #[serde(serialize_with = "Report::rendered")]
    ports: usize,
}

impl Report {
    fn rendered<S: Serializer>(ports: &usize, serializer: S) -> Result<S::Ok, S::Error> { serializer.collect_str(&format_args!("{ports} ports")) }
}

#[derive(Clone, Copy)]
enum Supervisor {
    Launchd,
    Systemd,
}

enum Tree<'a> {
    Leaf,
    Branch(&'a [Self]),
}

struct Window {
    width: usize,
}

impl Window {
    const MULTIPLE: usize = 3;
    const OFFSET: usize = 1;

    fn clamped(&self) -> usize { self.width.min(self.bound()) }

    fn bound(&self) -> usize { self.width.strict_mul(SHARED) } //~ single_reader

    fn squared(&self) -> usize { self.width.strict_mul(self.width).strict_add(Self::OFFSET) }

    fn tripled(&self) -> usize { self.width.strict_mul(Self::MULTIPLE).strict_add(Self::OFFSET) }
}

impl From<usize> for Window {
    fn from(width: usize) -> Self { Self { width } }
}

impl Scale for Window {
    const FACTOR: usize = 2;

    fn scale(&self) -> usize { self.width.strict_add(Self::FACTOR) }
}

#[expect(unsafe_code, reason = "native buffer fixture exercises ownership across C calls")]
unsafe extern "C" {
    fn malloc(size: usize) -> *mut c_void;
    fn memset(address: *mut c_void, byte: c_int, count: usize) -> *mut c_void;
    fn free(address: *mut c_void);
}

struct NativeBuffer(NonNull<c_void>);

#[expect(unsafe_code, reason = "the C allocation owns at least one initialized byte")]
impl NativeBuffer {
    fn initialized(bytes: NonZero<usize>, byte: c_int) -> Option<Self> {
        let address = NonNull::new(unsafe { malloc(bytes.get()) })?;
        unsafe { memset(address.as_ptr(), byte, bytes.get()) };
        Some(Self(address))
    }

    fn cleared(&mut self) { unsafe { memset(self.0.as_ptr(), 0, 1) }; }
}

#[expect(unsafe_code, reason = "the buffer address came from malloc")]
impl Drop for NativeBuffer {
    fn drop(&mut self) { unsafe { free(self.0.as_ptr()) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUPERVISORS]

fn halting(supervisor: Supervisor, width: usize) -> usize {
    let Supervisor::Launchd = supervisor else { return systemd::halted(width) };
    launchd::halted(width)
}

fn listing(supervisor: Supervisor, width: usize) -> usize {
    match supervisor {
        Supervisor::Launchd => launchd::listed(width),
        Supervisor::Systemd => systemd::listed(width),
    }
}

fn parsed(supervisor: Supervisor, text: &str) -> usize {
    match supervisor {
        Supervisor::Launchd => digits(text).min(LIMIT),
        Supervisor::Systemd => assignments(text),
    }
}

fn assignments(text: &str) -> usize {
    let assigned = |argument: &str| argument.split_once('=').is_some_and(|(name, value)| !name.is_empty() && !value.is_empty());
    text.split_ascii_whitespace().filter(|argument| assigned(argument)).count()
}

fn digits(text: &str) -> usize { text.chars().filter(char::is_ascii_digit).count() } //~ single_reader

fn summing(width: usize) -> usize { systemd::summed(width).strict_add(1) }

// --- [TEXT]

fn counted(text: &str) -> usize { vowels(text) }

//~v undestructured_closure_parameter
fn vowels(text: &str) -> usize { text.chars().filter(|letter| "aeiou".contains(*letter)).count() }

fn difference(before: &str, after: &str) -> usize { words(before).abs_diff(words(after)) }

fn words(text: &str) -> usize { text.split_ascii_whitespace().filter(|word| word.len() > 1).count() }

fn direct(text: &str) -> usize { text.len() }

fn first(text: &str) -> usize { trimmed(text).len() }

fn second(text: &str) -> usize { trimmed(text).len().strict_add(SHARED) }

fn trimmed(text: &str) -> &str { text.trim() }

fn outer(text: &str) -> usize {
    fn inner(text: &str) -> usize { text.split_whitespace().count() }
    inner(text)
}

fn titled() -> String { format!("{BANNER}:") }

// --- [MACRO_EXPANSION]

macro_rules! measured {
    ($text:expr) => {
        expanded($text)
    };
}

macro_rules! reader {
    ($name:ident, $read:expr) => {
        fn $name(width: usize) -> usize { $read(width) }
    };
}

fn measuring(text: &str) -> usize { measured!(text) }

fn expanded(text: &str) -> usize { text.chars().count() } //~ single_reader

fn scaled(width: usize) -> usize { width.strict_add(1) } //~ single_reader

reader!(widened, scaled);

// --- [VISIBILITY]

pub fn exported(text: &str) -> usize { text.len().strict_add(SHARED) } //~ single_reader

fn relayed(text: &str) -> usize { exported(text).strict_mul(2) }

fn engined() -> u8 { shared::reached().strict_add(1) }

fn escaped_visible(text: &str) -> usize { escaped_hidden(text).strict_add(1) }

fn escaped_hidden(text: &str) -> usize { text.chars().filter(char::is_ascii_uppercase).count() }

fn raw_visible(text: &str) -> usize { raw_hidden(text).strict_add(1) }

fn raw_hidden(text: &str) -> usize { text.chars().filter(char::is_ascii_digit).count().strict_mul(2) }

fn visible(text: &str) -> usize { hidden(text) }

fn hidden(text: &str) -> usize { text.bytes().filter(u8::is_ascii_uppercase).count() }

#[cfg(any())]
fn stripped() -> usize { hidden("") }

// --- [DIMENSIONS]

fn built(width: usize) -> Window { Window::from(width) }

fn compared(width: usize) -> usize { spanned(&Window { width }, &Window { width: 1 }) }

fn spanned(left: &Window, right: &Window) -> usize { left.width.abs_diff(right.width) } //~ single_reader

fn gridded(grid: &Grid) -> usize { framed(grid).strict_add(WIDTH) }

fn framed(grid: &Grid) -> usize { grid.cells.len() } //~ single_reader

fn halved(width: usize) -> usize { width.strict_div(2) } //~ single_reader

fn outlined(side: usize) -> usize { shapes::perimeter(side).strict_add(shapes::area(side)) }

fn padded() -> usize { [1_u8; DEPTH + 1].len() }

fn sided(side: usize) -> usize { geometry::Square::new(side).side() }

fn sized() -> [u8; SIZE] { [0; SIZE] }

// --- [CONTROL_FLOW]

fn grade(score: u8) -> u8 { graded(score).strict_add(1) }

fn graded(score: u8) -> u8 { if score > 4 { if score > 7 { 2 } else { 1 } } else { 0 } } //~ single_reader

fn layered(width: usize) -> usize {
    fn middle(width: usize) -> usize {
        fn innermost(width: usize) -> usize { lifted(width).strict_add(1) }
        innermost(width)
    }
    middle(width)
}

fn lifted(width: usize) -> usize { if width > 2 { width.strict_sub(2) } else { 0 } } //~ single_reader

fn ranking(score: usize, limit: usize) -> usize { if score > 1 { if limit > 2 { ranked(score) } else { 1 } } else { 0 } }

fn ranked(score: usize) -> usize {
    match score {
        0 => 0,
        _ => [1, 2].into_iter().filter(|&level| level < score).count(),
    }
}

fn started(steps: usize) -> usize { countdown(steps).strict_add(1) }

fn countdown(steps: usize) -> usize { if steps == 0 { 0 } else { countdown(steps.strict_sub(1)) } } //~ single_reader

fn stepped(cursor: &Cursor) -> [usize; 2] { [advanced(cursor), rewound(cursor)] }

fn advanced(cursor: &Cursor) -> usize { cursor.position.strict_add(1) } //~ single_reader

fn rewound(cursor: &Cursor) -> usize { cursor.position.saturating_sub(1) } //~ single_reader

fn wrapped(width: usize) -> usize {
    fn unwrapped(width: usize) -> usize { floored(width).strict_mul(2) }
    unwrapped(width)
}

fn floored(width: usize) -> usize { if width.is_power_of_two() { width } else { width.next_power_of_two() } } //~ single_reader

// --- [COLLECTIONS]

fn doubled<T: Copy>(item: T) -> [Option<T>; 2] { [optional(item); 2] }

fn optional<T>(item: T) -> Option<T> { Some(item) } //~ single_reader

fn paired<T>(item: T) -> (Vec<T>, T)
where T: Copy {
    (listed(item), item)
}

fn listed<T>(item: T) -> Vec<T> { vec![item] } //~ single_reader

fn tripled<T: Copy>(item: T) -> Vec<T> { repeated(item, 3) }

//~v manual_map_or_default
fn repeated<T: Copy>(item: T, levels: usize) -> Vec<T> { levels.checked_sub(1).map_or_else(Vec::new, |rest| [vec![item], repeated(item, rest)].concat()) } //~ single_reader

fn composite(value: &Tree<'_>) -> bool { leaves(value) > 1 }

fn leaves(value: &Tree<'_>) -> usize {
    fn count(value: &Tree<'_>) -> usize {
        match value {
            Tree::Branch(items) => items.iter().map(count).sum(),
            Tree::Leaf => 1,
        }
    }
    count(value)
}

// --- [STORAGE]

fn kept() -> u8 { KEPT }

fn native_buffer(bytes: NonZero<usize>, byte: c_int) -> Option<NativeBuffer> {
    let mut buffer = NativeBuffer::initialized(bytes, byte)?;
    buffer.cleared();
    Some(buffer)
}

fn port(index: usize) -> Option<u16> { PORTS.get(index).copied() }

const fn seed() -> u8 { 3 } //~ single_reader

fn opened() -> u8 { 1 }

fn closed() -> u8 { 0 }

// --- [WATCH_CHANNELS]

fn listened(steps: &[u8]) -> Vec<u8> {
    let (sender, _) = watch::channel(Vec::new());
    steps.iter().for_each(|&step| sender.send_modify(|held| heard(held, step)));
    steps.iter().for_each(|&step| sender.send_modify(|held| pushed(held, step)));
    steps.iter().for_each(|_| _ = black_box(drained(steps)));
    sender.borrow().clone()
}

fn heard(held: &mut Vec<u8>, step: u8) {
    match held.last() {
        Some(&last) if last > step => held.retain(|&kept| kept < last),
        _ => held.push(step),
    }
}

fn pushed(held: &mut Vec<u8>, step: u8) { held.push(step.strict_add(1)) } //~ single_reader

fn drained(steps: &[u8]) -> usize {
    match steps.split_first() {
        Some((&first, rest)) => rest.iter().filter(|&&step| step > first).map(|&step| [step].into_iter().filter(|&kept| kept > 1).count()).sum(),
        None => 0,
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main]
async fn main() {
    fn narrowed(width: usize) -> usize { halved(width).strict_add(1) }
    let window = Window { width: 3 };
    let grid = Grid { cells: [0; 4] };
    let cursor = Cursor { position: 2 };
    black_box(&stepped(&cursor));
    black_box(&(
        parsed(Supervisor::Launchd, "a1b2"),
        parsed(Supervisor::Systemd, "x=1 y=2"),
        started(3),
        first(" x "),
        second(" y "),
        titled(),
        direct("z"),
        measuring("w"),
        window.clamped(),
        window.squared(),
    ));
    black_box(&(built(5).width, relayed("e"), visible("v"), outer("o"), sided(4), Report { ports: 6 }, widened(2), narrowed(8), compared(5)));
    black_box(&(padded(), gridded(&grid), SEED, STEPS, window.tripled(), window.scale(), grid.scale()));
    black_box(&(Buffer { items: vec![1_u16] }.bytes(), sized(), port(1), kept(), counted("a"), grade(6), wrapped(3), layered(5), paired(4_u8), doubled(5_u8), tripled(7_u8)));
    black_box((raw_visible("12"), escaped_visible("AB"), outlined(3), difference("hi a", "hi bye")));
    black_box((listing(Supervisor::Launchd, 2), listing(Supervisor::Systemd, 2), halting(Supervisor::Systemd, 40), halting(Supervisor::Launchd, 40), summing(1), engined()));
    black_box(composite(&Tree::Branch(&[Tree::Leaf, Tree::Branch(&[Tree::Leaf])])));
    black_box(native_buffer(NonZero::<usize>::MIN, 7));
    black_box((listened(&[3, 1]), ranking(3, 4)));
}
