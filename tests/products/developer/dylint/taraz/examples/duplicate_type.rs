#![cfg_attr(dylint_lib = "taraz", allow(discarded_error, let_discard, single_reader, untyped_error, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::cmp::Ordering;
use core::fmt;
use core::hint::black_box;
use core::num::NonZero;
use core::ops::Range;
use std::io;
use std::process::{ExitStatus, Output};
use std::sync::mpsc;

use serde::Serialize;

// --- [MODULES] -------------------------------------------------------------------------

mod contracts {

    // --- [MODULES] ---------------------------------------------------------------------

    mod first {

        // --- [TYPES] -------------------------------------------------------------------

        #[derive(Debug)]
        pub(super) struct Record {
            secret: u16,
            enabled: bool,
        }

        // --- [OPERATIONS] --------------------------------------------------------------

        pub(super) fn values() -> usize {
            let record = Record { secret: 1, enabled: true };
            usize::from(record.secret).strict_add(usize::from(record.enabled))
        }
    }

    mod last {

        // --- [TYPES] -------------------------------------------------------------------

        #[derive(Debug)]
        pub(super) struct Record {
            secret: u16,
            enabled: bool,
        }

        // --- [OPERATIONS] --------------------------------------------------------------

        pub(super) fn values() -> usize {
            let record = Record { secret: 2, enabled: false };
            usize::from(record.secret).strict_add(usize::from(record.enabled))
        }
    }

    // --- [TYPES] -----------------------------------------------------------------------

    #[derive(Debug)]
    struct Forward<T> {
        first: T,
        last: T,
    }

    #[derive(Debug)]
    struct Reverse<T> {
        last: T,
        first: T,
    }

    #[derive(Debug)]
    struct Plain {
        item: u32,
        active: bool,
    }

    #[derive(Debug)]
    #[repr(C, align(32))]
    struct Aligned {
        item: u32,
        active: bool,
    }

    #[derive(Debug)]
    enum Rising {
        Low,
        High,
    }

    #[derive(Debug)]
    enum Falling {
        High,
        Low,
    }

    #[derive(Debug)]
    #[repr(i8)]
    //~v duplicate_type
    enum NativeOrder {
        Less = -1,
        Equal,
        Greater,
    }

    #[derive(Debug)]
    struct Packet<const N: usize> {
        data: [u8; N],
        stamp: u8,
    }

    #[derive(Debug)]
    //~v duplicate_type
    struct Echo<const N: usize> {
        data: [u8; N],
        stamp: u8,
    }

    #[derive(Debug)]
    //~v duplicate_type
    struct Numbered<const N: usize> {
        level: u16,
        ready: bool,
    }

    #[derive(Debug)]
    struct Unnumbered {
        level: u16,
        ready: bool,
    }

    #[derive(Debug)]
    //~v duplicate_type
    struct Defaulted<const N: usize = 4> {
        level: u16,
        ready: bool,
    }

    #[derive(Debug)]
    //~v duplicate_type
    struct Strict<T: Clone> {
        payload: T,
        rank: u8,
    }

    #[derive(Debug)]
    struct Loose<T> {
        payload: T,
        rank: u8,
    }

    #[derive(Debug)]
    //~v duplicate_type
    struct Fixed {
        text: &'static str,
        count: u8,
    }

    #[derive(Debug)]
    struct Borrowed<'a> {
        text: &'a str,
        count: u8,
    }

    #[derive(Debug)]
    //~v duplicate_type
    struct Joined<'a> {
        first: &'a str,
        last: &'a str,
    }

    #[derive(Debug)]
    struct Split<'a, 'b> {
        first: &'a str,
        last: &'b str,
    }

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(super) fn values() -> usize {
        let (forward, reverse) = (Forward { first: String::from("first"), last: String::from("last") }, Reverse { last: String::from("last"), first: String::from("first") });
        let (plain, aligned) = (Plain { item: 1, active: true }, Aligned { item: 2, active: false });
        let (packet, echo) = (Packet { data: [1, 2], stamp: 3 }, Echo { data: [4, 5], stamp: 6 });
        let (numbered, unnumbered, defaulted) = (Numbered::<3> { level: 1, ready: true }, Unnumbered { level: 2, ready: false }, Defaulted::<4> { level: 3, ready: true });
        let (strict, loose) = (Strict { payload: String::from("strict"), rank: 1 }, Loose { payload: String::from("loose"), rank: 2 });
        let text = String::from("borrowed");
        let (fixed, borrowed) = (Fixed { text: "fixed", count: 3 }, Borrowed { text: &text, count: 4 });
        let (joined, split) = (Joined { first: &text, last: &text }, Split { first: &text, last: "split" });
        super::black_box((Rising::Low, Rising::High, Falling::High, Falling::Low, NativeOrder::Less, NativeOrder::Equal, NativeOrder::Greater));
        super::black_box((plain.item, plain.active, aligned.item, aligned.active, packet.data, packet.stamp, echo.data, echo.stamp, strict.rank, loose.rank, fixed.count, borrowed.count));
        super::black_box((numbered.level, numbered.ready, unnumbered.level, unnumbered.ready, defaulted.level, defaulted.ready));
        [forward.first, forward.last, reverse.first, reverse.last, strict.payload, loose.payload]
            .iter()
            .map(String::len)
            .sum::<usize>()
            .strict_add([fixed.text, borrowed.text, joined.first, joined.last, split.first, split.last].iter().map(|text| text.len()).sum::<usize>())
            .strict_add(first::values())
            .strict_add(last::values())
    }
}

mod distinct_behavior {

    // --- [TYPES] -----------------------------------------------------------------------

    trait Code {
        const CODE: u8;
    }

    trait Output {
        type Value;
    }

    trait Format<T> {}

    #[derive(Debug)]
    struct FirstCode {
        major: u8,
        minor: u8,
    }

    impl Code for FirstCode {
        const CODE: u8 = 1;
    }

    #[derive(Debug)]
    struct LastCode {
        major: u8,
        minor: u8,
    }

    impl Code for LastCode {
        const CODE: u8 = 2;
    }

    #[derive(Debug)]
    struct ByteOutput {
        major: u8,
        minor: u8,
    }

    impl Output for ByteOutput {
        type Value = u8;
    }

    #[derive(Debug)]
    struct WordOutput {
        major: u8,
        minor: u8,
    }

    impl Output for WordOutput {
        type Value = u16;
    }

    #[derive(Debug)]
    struct ByteFormat {
        major: u8,
        minor: u8,
    }

    impl Format<u8> for ByteFormat {}

    #[derive(Debug)]
    struct WordFormat {
        major: u8,
        minor: u8,
    }

    impl Format<u16> for WordFormat {}

    #[derive(Debug)]
    struct FirstMethod {
        major: u8,
        minor: u8,
    }

    impl FirstMethod {
        fn value(&self) -> u8 { self.major.strict_add(1) }
    }

    #[derive(Debug)]
    struct LastMethod {
        major: u8,
        minor: u8,
    }

    impl LastMethod {
        fn value(&self) -> u8 { self.major.strict_add(2) }
    }

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(super) fn values() -> [u8; 12] {
        let (first, last) = (FirstCode { major: 1, minor: 2 }, LastCode { major: 3, minor: 4 });
        let (byte, word) = (ByteOutput { major: 5, minor: 6 }, WordOutput { major: 7, minor: 8 });
        let (byte_format, word_format) = (ByteFormat { major: 9, minor: 10 }, WordFormat { major: 11, minor: 12 });
        let (first_method, last_method) = (FirstMethod { major: 13, minor: 14 }, LastMethod { major: 15, minor: 16 });
        let _: Option<<ByteOutput as Output>::Value> = None;
        let _: Option<<WordOutput as Output>::Value> = None;
        let _: &dyn Format<u8> = &byte_format;
        let _: &dyn Format<u16> = &word_format;
        [
            first.major.strict_add(first.minor),
            last.minor.strict_add(last.major),
            byte.major.strict_add(byte.minor),
            word.minor.strict_add(word.major),
            byte_format.major.strict_add(byte_format.minor),
            word_format.minor.strict_add(word_format.major),
            FirstCode::CODE,
            LastCode::CODE,
            first_method.value(),
            last_method.value(),
            first_method.minor,
            last_method.minor,
        ]
    }
}

mod mapped_fields {

    // --- [TYPES] -----------------------------------------------------------------------

    trait Mode {
        fn mode(&self) -> bool;
    }

    #[derive(Debug)]
    enum Source {
        Pair(u8, u8),
        Empty,
    }

    #[derive(Debug)]
    enum Reordered {
        Swapped(u8, u8),
        Done,
    }

    #[derive(Debug)]
    enum Repeated {
        Duplicated(u8, u8),
        End,
    }

    #[derive(Debug)]
    //~v duplicate_type
    enum Renamed {
        Values(u8, u8),
        Finished,
    }

    #[derive(Debug)]
    enum Projected {
        Pair,
        Empty,
    }

    #[derive(Debug)]
    struct DomainRange {
        start: u32,
        end: u32,
    }

    impl Mode for DomainRange {
        fn mode(&self) -> bool { self.start < self.end }
    }

    impl Mode for core::ops::Range<u32> {
        fn mode(&self) -> bool { self.start > self.end }
    }

    // --- [OPERATIONS] ------------------------------------------------------------------

    const fn reordered(source: Source) -> Reordered {
        match source {
            Source::Pair(first, last) => Reordered::Swapped(last, first),
            Source::Empty => Reordered::Done,
        }
    }

    const fn repeated(source: Source) -> Repeated {
        match source {
            Source::Pair(first, _) => Repeated::Duplicated(first, first),
            Source::Empty => Repeated::End,
        }
    }

    const fn renamed(source: Source) -> Renamed {
        match source {
            Source::Pair(first, last) => Renamed::Values(first, last),
            Source::Empty => Renamed::Finished,
        }
    }

    const fn projected(source: Source) -> Projected {
        match source {
            Source::Pair(..) => Projected::Empty,
            Source::Empty => Projected::Pair,
        }
    }

    pub(super) fn values() -> ([[[u8; 2]; 2]; 3], [bool; 4]) {
        (
            [
                [reordered(Source::Pair(1, 2)), reordered(Source::Empty)].map(|value| match value {
                    Reordered::Swapped(first, last) => [first, last],
                    Reordered::Done => [0, 0],
                }),
                [repeated(Source::Pair(3, 4)), repeated(Source::Empty)].map(|value| match value {
                    Repeated::Duplicated(first, last) => [first, last],
                    Repeated::End => [0, 0],
                }),
                [renamed(Source::Pair(5, 6)), renamed(Source::Empty)].map(|value| match value {
                    Renamed::Values(first, last) => [first, last],
                    Renamed::Finished => [0, 0],
                }),
            ],
            [DomainRange { start: 7, end: 8 }.mode(), (9_u32..10).mode(), matches!(projected(Source::Pair(11, 12)), Projected::Pair), matches!(projected(Source::Empty), Projected::Empty)],
        )
    }
}

// --- [TYPES] ---------------------------------------------------------------------------

trait Gate {
    fn open(&self) -> bool;
}

#[derive(Debug)]
struct Origin {
    host: String,
    port: u16,
}

#[derive(Debug)]
//~v duplicate_type
struct Endpoint {
    host: String,
    port: u16,
}

#[derive(Debug)]
struct User {
    id: u32,
    name: String,
    email: String,
}

#[derive(Debug)]
struct Group {
    id: u32,
    name: String,
    size: u32,
}

#[derive(Debug)]
struct Users {
    items: Vec<User>,
    cursor: Option<String>,
}

#[derive(Debug)]
//~v duplicate_type
struct Groups {
    items: Vec<Group>,
    cursor: Option<String>,
}

#[derive(Debug)]
struct Paged<T> {
    entries: Vec<T>,
    next: Option<String>,
}

#[derive(Debug)]
//~v duplicate_type
struct Members {
    entries: Vec<User>,
    next: Option<String>,
}

#[derive(Debug)]
//~v duplicate_type
enum Event {
    Moved { x: f64, y: f64 },
    Clicked { x: f64, y: f64 },
}

#[derive(Debug)]
enum Request {
    Fetch { host: String, port: u16 }, //~ duplicate_type
    Close,
}

#[derive(Debug)]
struct Link {
    host: String,
    path: String,
    scheme: String,
}

#[derive(Debug)]
//~v duplicate_type
struct Location {
    host: String,
    path: String,
}

#[derive(Debug)]
struct Meters(f64);

#[derive(Debug)]
struct Seconds(f64);

#[derive(Debug)]
struct Interval {
    from: u32,
    to: u32,
}

#[derive(Debug)]
struct Address {
    port: NonZero<u16>,
    limit: NonZero<u32>,
}

#[derive(Debug)]
//~v duplicate_type
struct AddressDto {
    port: u16,
    limit: u32,
}

#[derive(Debug)]
struct Account {
    login: String,
    email: String,
}

#[derive(Debug)]
//~v duplicate_type
struct AccountRow {
    user: String,
    address: String,
}

#[derive(Debug)]
struct Celsius(f64);

#[derive(Debug)]
struct Reading(f64); //~ duplicate_type

#[derive(Debug)]
struct Fahrenheit(f64);

#[derive(Debug)]
struct Pixel {
    column: i32,
    row: i32,
}

impl fmt::Display for Pixel {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{}x{}", self.column, self.row) }
}

#[derive(Debug)]
struct Cell {
    column: i32,
    row: i32,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Contact {
    given: String,
    family: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "kebab-case")]
struct Card {
    given: String,
    family: String,
}

#[derive(Debug)]
enum Figure {
    Circle { radius: f64 },
    Rectangle { width: f64, height: f64 },
}

#[derive(Debug)]
enum Shape {
    Circle(f64),
    Square(f64),
}

#[derive(Debug, PartialEq, Eq)]
//~v duplicate_type
enum ShapeKind {
    Circle,
    Square,
}

impl Shape {
    const fn kind(&self) -> ShapeKind {
        match self {
            Self::Circle(_) => ShapeKind::Circle,
            Self::Square(_) => ShapeKind::Square,
        }
    }

    const fn side(&self) -> f64 {
        match *self {
            Self::Circle(radius) => radius,
            Self::Square(side) => side,
        }
    }
}

#[derive(Debug)]
enum Token {
    Word(String),
    Number(u32),
}

#[derive(Debug, PartialEq, Eq)]
enum Order {
    Less,
    Equal,
    Greater,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    Start,
    Stop,
}

#[derive(Debug, PartialEq, Eq)]
//~v duplicate_type
enum Signal {
    Begin,
    End,
}

#[derive(Debug)]
struct Either {
    left: bool,
    right: bool,
}

impl Gate for Either {
    fn open(&self) -> bool { self.left || self.right }
}

#[derive(Debug)]
struct Both {
    left: bool,
    right: bool,
}

impl Gate for Both {
    fn open(&self) -> bool { self.left && self.right }
}

#[derive(Debug)]
struct Notice<M, P> {
    method: M,
    params: P,
}

#[derive(Debug)]
//~v duplicate_type
struct Invocation<M, P> {
    method: M,
    params: Option<P>,
}

#[derive(Debug, PartialEq, Eq)]
enum Trend {
    Falling,
    Flat,
    Rising,
}

#[derive(Debug)]
enum Message {
    Text(String),
    Bytes(Vec<u8>),
}

#[derive(Debug)]
//~v duplicate_type
enum Frame {
    Text(String),
    Bytes(Vec<u8>),
}

#[derive(Debug, PartialEq, Eq)]
enum Threshold {
    Trace,
    Debug,
    Info,
    Warn,
}

#[derive(Debug, PartialEq, Eq)]
enum Extreme {
    Min,
    Max,
}

#[derive(Debug)]
//~v duplicate_type
struct Bounds {
    start: u32,
    end: u32,
}

#[derive(Debug, Clone, Copy)]
struct Span {
    start: u64,
    end: u64,
}

#[derive(Debug)]
struct Window {
    start: usize,
    end: usize,
}

impl Window {
    const fn width(&self) -> usize { self.end.saturating_sub(self.start) }
}

#[derive(Debug)]
struct Logged {
    status: ExitStatus,
    stdout: Vec<u8>,
    stderr: String,
}

#[derive(Debug)]
//~v duplicate_type
struct Captured {
    status: ExitStatus,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
}

#[derive(Debug)]
//~v duplicate_type
enum Rejected<T> {
    Full(T),
    Disconnected(T),
}

#[derive(Debug)]
enum Maybe<T> {
    Some(T),
    None,
}

#[derive(Debug)]
//~v duplicate_type
enum Outcome<T, E> {
    Ok(T),
    Err(E),
}

#[derive(Debug)]
enum Pending<T> {
    Ok(T),
    Err(String),
    Waiting,
}

#[derive(Debug, thiserror::Error)]
//~v duplicate_type
enum ManifestError {
    #[error("cannot read the manifest")]
    Read(#[source] io::Error),
    #[error("cannot write the manifest")]
    Write(#[source] io::Error),
    #[error("manifest names no package")]
    Unnamed,
}

#[derive(Debug, thiserror::Error)]
//~v duplicate_type
enum ServeError<X> {
    #[error("cannot start the runtime")]
    Runtime(#[source] io::Error),
    #[error("cannot serve the endpoint")]
    Serve(#[source] io::Error),
    #[error("endpoint failed")]
    Endpoint(#[source] X),
}

#[derive(Debug, thiserror::Error)]
enum SettingsError {
    #[error(transparent)]
    File(#[from] io::Error),
    #[error("cannot start the runtime")]
    Runtime(#[source] io::Error),
}

#[derive(Debug, thiserror::Error)]
//~v duplicate_type
enum SchemaError {
    #[error("{path} breaks the schema at line {line}")]
    Invalid { path: String, line: u32 },
    #[error("{path} ends at line {line}")]
    Truncated { path: String, line: u32 },
    #[error("schema holds {0} keys")]
    Oversized(usize),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRUCT_CONVERSIONS]

fn row(account: &Account) -> (String, String) {
    let row = AccountRow { user: account.login.clone(), address: account.email.clone() };
    (row.user, row.address)
}

fn decoded(dto: &AddressDto) -> u16 {
    #[derive(Debug)]
    //~v duplicate_type
    struct Shim {
        port: u16,
        limit: u32,
    }
    let shim = Shim { port: dto.port, limit: dto.limit };
    shim.port.strict_add(u16::try_from(shim.limit).unwrap_or_default())
}

fn located(link: &Link) -> Location { Location { host: link.host.clone(), path: link.path.clone() } }

const fn reading(celsius: &Celsius) -> Reading { Reading(celsius.0) }

const fn fahrenheit(celsius: &Celsius) -> Fahrenheit { Fahrenheit(celsius.0.mul_add(1.8, 32.0)) }

// --- [ENUM_CONVERSIONS]

const fn signal(phase: Phase) -> Signal {
    match phase {
        Phase::Start => Signal::Begin,
        Phase::Stop => Signal::End,
    }
}

const fn order(ordering: Ordering) -> Order {
    match ordering {
        Ordering::Less => Order::Less,
        Ordering::Equal => Order::Equal,
        Ordering::Greater => Order::Greater,
    }
}

const fn trend(ordering: Ordering) -> Trend {
    match ordering {
        Ordering::Less => Trend::Falling,
        Ordering::Equal => Trend::Flat,
        Ordering::Greater => Trend::Rising,
    }
}

fn framed(message: Message) -> Frame {
    match message {
        Message::Text(text) => Frame::Text(text),
        Message::Bytes(bytes) => Frame::Bytes(bytes),
    }
}

const fn threshold(rank: u8) -> Threshold {
    match rank {
        0 => Threshold::Trace,
        1 => Threshold::Debug,
        2 => Threshold::Info,
        _ => Threshold::Warn,
    }
}

const fn extreme(high: bool) -> Extreme { if high { Extreme::Max } else { Extreme::Min } }

// --- [STANDARD_LIBRARY_CONVERSIONS]

fn captured(output: Output) -> Captured { Captured { status: output.status, stdout: output.stdout, stderr: output.stderr } }

fn rejected(sender: &mpsc::SyncSender<u8>) -> Option<Rejected<u8>> {
    match sender.try_send(1) {
        Ok(()) => None,
        Err(mpsc::TrySendError::Full(value)) => Some(Rejected::Full(value)),
        Err(mpsc::TrySendError::Disconnected(value)) => Some(Rejected::Disconnected(value)),
    }
}

fn maybe(value: Option<u8>) -> Maybe<u8> { value.map_or(Maybe::None, Maybe::Some) }

const fn outcome(value: Result<u8, u16>) -> Outcome<u8, u16> {
    match value {
        Ok(held) => Outcome::Ok(held),
        Err(error) => Outcome::Err(error),
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let origin = Origin { host: String::from("local"), port: 80 };
    let endpoint = Endpoint { host: origin.host.clone(), port: origin.port };
    let users = Users { items: vec![User { id: 1, name: String::from("ada"), email: String::from("ada@example.com") }], cursor: None };
    let groups = Groups { items: vec![Group { id: 2, name: String::from("core"), size: 3 }], cursor: Some(String::from("next")) };
    let people = users.items.iter().map(|user| (user.id, user.name.len(), user.email.len())).collect::<Vec<_>>();
    let teams = groups.items.iter().map(|group| (group.id, group.size, group.name.len())).collect::<Vec<_>>();
    let paged = Paged { entries: vec![1_u8], next: None };
    let members = Members { entries: Vec::new(), next: Some(String::from("next")) };
    let moved = [Event::Moved { x: 1.0_f64, y: 2.0_f64 }, Event::Clicked { x: 3.0_f64, y: 4.0_f64 }]
        .iter()
        .map(|event| match *event {
            Event::Moved { x, y } | Event::Clicked { x, y } => x + y,
        })
        .sum::<f64>();
    let fetched = [Request::Fetch { host: endpoint.host, port: endpoint.port }, Request::Close]
        .iter()
        .map(|request| match request {
            Request::Fetch { host, port } => (host.len(), *port),
            Request::Close => (0, 0),
        })
        .collect::<Vec<_>>();
    let location = located(&Link { host: String::from("example.com"), path: String::from("/"), scheme: String::from("https") });
    let link = Link { host: location.host, path: location.path, scheme: String::from("http") };
    let address = Address { port: NonZero::<u16>::MIN, limit: NonZero::<u32>::MIN };
    let dto = AddressDto { port: u16::from(address.port), limit: u32::from(address.limit) };
    let contact = Contact { given: String::from("ada"), family: String::from("lovelace") };
    let card = Card { given: String::from("grace"), family: String::from("hopper") };
    let area = [Figure::Circle { radius: 1.0_f64 }, Figure::Rectangle { width: 1.0_f64, height: 2.0_f64 }]
        .iter()
        .map(|figure| match *figure {
            Figure::Circle { radius } => radius * radius,
            Figure::Rectangle { width, height } => width * height,
        })
        .sum::<f64>();
    let (meters, seconds, interval) = (Meters(1.0), Seconds(2.0), Interval { from: 1, to: 2 });
    let (pixel, cell) = (Pixel { column: 1, row: 2 }, Cell { column: 3, row: 4 });
    let shapes = [Shape::Circle(1.0), Shape::Square(2.0)];
    let kinds = shapes.iter().filter(|shape| shape.kind() == ShapeKind::Circle).count();
    let sides = shapes.iter().map(Shape::side).sum::<f64>();
    let tokens = [Token::Word(String::from("a")), Token::Number(1)]
        .iter()
        .map(|token| match token {
            Token::Word(word) => word.len(),
            Token::Number(number) => usize::from(*number > 0),
        })
        .sum::<usize>();
    let ordered = order(1_u8.cmp(&2)) == Order::Less && trend(2_u8.cmp(&2)) == Trend::Flat;
    let lengths = [framed(Message::Text(String::from("hi"))), framed(Message::Bytes(vec![1]))]
        .iter()
        .map(|frame| match frame {
            Frame::Text(text) => text.len(),
            Frame::Bytes(bytes) => bytes.len(),
        })
        .collect::<Vec<_>>();
    let levels = threshold(3) == Threshold::Warn;
    let extremes = extreme(true) == Extreme::Max && extreme(false) == Extreme::Min && NonZero::<u16>::MAX > NonZero::<u16>::MIN;
    let ranges: (Range<u32>, Bounds, Span, Window) = (0..1, Bounds { start: 0, end: 1 }, Span { start: 2, end: 3 }, Window { start: 4, end: 5 });
    let logged = Logged { status: ExitStatus::default(), stdout: Vec::new(), stderr: String::new() };
    let output = captured(Output { status: ExitStatus::default(), stdout: Vec::new(), stderr: Vec::new() });
    let (sender, _receiver) = mpsc::sync_channel::<u8>(1);
    let pending = [Pending::Ok(1_u8), Pending::Err(String::new()), Pending::Waiting]
        .iter()
        .map(|state| match state {
            Pending::Ok(value) => usize::from(*value),
            Pending::Err(error) => error.len(),
            Pending::Waiting => 0,
        })
        .sum::<usize>();
    black_box(&(
        [moved, area, meters.0, seconds.0, sides],
        (people, users.cursor, teams, groups.cursor, fetched, paged.entries, paged.next, members.entries, members.next),
        [contact.given, contact.family, card.given, card.family, link.host, link.path, link.scheme],
        [interval.from, interval.to, u32::from(dto.port), dto.limit, ranges.0.end, ranges.1.start, ranges.1.end],
        (pixel.to_string(), Pixel { column: 5, row: 6 }.to_string(), decoded(&dto), cell.column, cell.row, kinds, tokens, ordered, lengths),
        (levels, extremes, ranges.2.start, ranges.2.end, ranges.3.width(), rejected(&sender)),
        (logged.status, logged.stdout, logged.stderr, output.status, output.stdout, output.stderr),
        (maybe(Some(1)), outcome(Ok(1)), pending, {
            let (notice, invocation) = (Notice { method: 1_u8, params: 2_u8 }, Invocation { method: 1_u8, params: Some(2_u8) });
            (notice.method, notice.params, invocation.method, invocation.params)
        }),
        (row(&Account { login: String::from("ada"), email: String::from("ada@example.com") }), reading(&Celsius(1.0)).0, fahrenheit(&Celsius(2.0)).0),
        (signal(Phase::Start) == Signal::Begin, signal(Phase::Stop) == Signal::End, Either { left: true, right: false }.open(), Both { left: true, right: true }.open()),
        [ManifestError::Read(io::Error::from(io::ErrorKind::NotFound)), ManifestError::Write(io::Error::from(io::ErrorKind::PermissionDenied)), ManifestError::Unnamed].map(|error| error.to_string()),
        [SchemaError::Invalid { path: String::from("a"), line: 1 }, SchemaError::Truncated { path: String::from("b"), line: 2 }, SchemaError::Oversized(3)].map(|error| error.to_string()),
        [ServeError::Runtime(io::Error::from(io::ErrorKind::NotFound)), ServeError::Serve(io::Error::from(io::ErrorKind::AddrInUse)), ServeError::Endpoint(fmt::Error)].map(|error| error.to_string()),
        [SettingsError::File(io::Error::from(io::ErrorKind::NotFound)), SettingsError::Runtime(io::Error::from(io::ErrorKind::OutOfMemory))].map(|error| error.to_string()),
    ));
    black_box(distinct_behavior::values());
    black_box(contracts::values());
    black_box(mapped_fields::values());
}
