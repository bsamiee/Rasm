#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, parameterizable_body, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use core::iter;

use serde::de::value;
use serde::{Deserialize, Deserializer};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct Port {
    number: u16,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Reply {
    Port(Port),
    Number(u16),
}

#[derive(Deserialize)]
enum Keyword {
    #[serde(rename = "READY")]
    Ready,
    #[serde(rename = "DONE", alias = "FINISHED")]
    Done,
}

#[derive(Deserialize)]
enum Delegated {
    #[serde(deserialize_with = "unit")]
    Unit,
}

struct Wrapped(Port);

impl<'de> Deserialize<'de> for Wrapped {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where D: Deserializer<'de> {
        Port::deserialize(deserializer).map(Self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn unit<'de, D>(deserializer: D) -> Result<(), D::Error>
where D: Deserializer<'de> {
    <()>::deserialize(deserializer)
}

// --- [JSON_VALUES]

fn decoded(text: &str) -> Result<Port, serde_json::Error> { Port::deserialize(&mut serde_json::Deserializer::from_str(text)) } //~ decode_without_path
//~| trailing_json

fn qualified(text: &str) -> Result<Reply, serde_json::Error> { <Reply as Deserialize>::deserialize(&mut serde_json::Deserializer::from_str(text)) } //~ decode_without_path
//~| trailing_json

fn converted(value: serde_json::Value) -> Result<Port, serde_json::Error> { Port::deserialize(value) } //~ decode_without_path

fn text(value: &serde_json::Value) -> Result<&str, serde_json::Error> { <&str>::deserialize(value) }

fn turbofished(text: &str) -> Result<Port, serde_json::Error> { serde_json::from_str::<Port>(text) } //~ decode_without_path decodes `Port`

fn passed(values: Vec<serde_json::Value>) -> Result<Vec<Port>, serde_json::Error> { values.into_iter().map(serde_json::from_value::<Port>).collect() } //~ decode_without_path decodes `Port`

fn document(text: &str) -> Result<serde_json::Value, serde_json::Error> { serde_json::from_str::<serde_json::Value>(text) }

fn documents(texts: &[&str]) -> Result<Vec<serde_json::Value>, serde_json::Error> { texts.iter().copied().map(serde_json::from_str::<serde_json::Value>).collect() }

// --- [INPUT_COMPLETION]

fn tracked(text: &str) -> Result<Wrapped, serde_path_to_error::Error<serde_json::Error>> { serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text)) } //~ trailing_json

fn dynamic(bytes: &[u8]) -> Result<serde_json::Value, serde_json::Error> { serde_json::Value::deserialize(&mut serde_json::Deserializer::from_slice(bytes)) } //~ trailing_json

fn manually_tracked(text: &str) -> Result<Port, serde_json::Error> {
    let mut track = serde_path_to_error::Track::new();
    Port::deserialize(serde_path_to_error::Deserializer::new(&mut serde_json::Deserializer::from_str(text), &mut track)) //~ trailing_json
}

fn named(bytes: &[u8]) -> Result<Port, serde_path_to_error::Error<serde_json::Error>> {
    let mut input = serde_json::Deserializer::from_slice(bytes);
    serde_path_to_error::deserialize(&mut input) //~ trailing_json
}

fn borrowed_temporary(bytes: &[u8]) -> Result<Port, serde_path_to_error::Error<serde_json::Error>> {
    let input = &mut serde_json::Deserializer::from_slice(bytes);
    serde_path_to_error::deserialize(input) //~ trailing_json call `Deserializer::end()`
}

fn finished_through_original(bytes: &[u8]) -> Result<Port, serde_json::Error> {
    let mut input = serde_json::Deserializer::from_slice(bytes);
    let borrowed = &mut input;
    Port::deserialize(borrowed).and_then(|port| input.end().map(|()| port)) //~ decode_without_path
}

fn finished_through_borrow(bytes: &[u8]) -> Result<Port, serde_json::Error> {
    let borrowed = &mut serde_json::Deserializer::from_slice(bytes);
    Port::deserialize(&mut *borrowed).and_then(|port| borrowed.end().map(|()| port)) //~ decode_without_path
}

fn complete(bytes: &[u8]) -> Result<Port, serde_json::Error> {
    let mut input = serde_json::Deserializer::from_slice(bytes);
    let mut track = serde_path_to_error::Track::new();
    Port::deserialize(serde_path_to_error::Deserializer::new(&mut input, &mut track)).and_then(|port| input.end().map(|()| port))
}

// --- [STREAMS]

fn sequence(bytes: &[u8]) -> Result<Vec<Port>, serde_json::Error> { serde_json::Deserializer::from_slice(bytes).into_iter().collect() }

fn successive(bytes: &[u8], count: usize) -> Result<Vec<Port>, serde_path_to_error::Error<serde_json::Error>> {
    let mut input = serde_json::Deserializer::from_slice(bytes);
    iter::repeat_n((), count).map(|()| serde_path_to_error::deserialize(&mut input)).collect()
}

// --- [VALUE_DESERIALIZERS]

fn keyword(text: &str) -> Result<Keyword, value::Error> { Keyword::deserialize(value::StrDeserializer::new(text)) }

fn keyword_json(text: &str) -> Result<Keyword, serde_json::Error> { Keyword::deserialize(&mut serde_json::Deserializer::from_str(text)) } //~ decode_without_path
//~| trailing_json

fn scalar_record(text: &str) -> Result<Port, value::Error> { Port::deserialize(value::StrDeserializer::new(text)) } //~ decode_without_path

fn empty_map() -> Result<Port, value::Error> { Port::deserialize(value::MapDeserializer::new(iter::empty::<(&str, u16)>())) }

fn keyed(number: u16) -> Result<Port, value::Error> { Port::deserialize(value::MapDeserializer::new(iter::once(("number", number)))) } //~ decode_without_path

fn empty_sequence() -> Result<Vec<Reply>, value::Error> { Vec::deserialize(value::SeqDeserializer::new(iter::empty::<u16>())) }

fn indexed(number: u16) -> Result<Vec<Reply>, value::Error> { Vec::deserialize(value::SeqDeserializer::new(iter::once(number))) } //~ decode_without_path

fn missing() -> Result<Option<Port>, value::Error> { Option::deserialize(value::UnitDeserializer::new()) }

fn custom_unit(text: &str) -> Result<Delegated, value::Error> { Delegated::deserialize(value::StrDeserializer::new(text)) } //~ decode_without_path

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let read = |port: Port| port.number;
    black_box(&(
        decoded("{}").map(read),
        qualified("1").map(|reply| match reply {
            Reply::Port(port) => read(port),
            Reply::Number(number) => number,
        }),
        converted(serde_json::Value::Null).map(read),
        tracked("{}").map(|Wrapped(port)| read(port)),
        text(&serde_json::Value::Null).map(str::len),
        turbofished("{}").map(read),
        passed(vec![serde_json::Value::Null]),
        document("null"),
        documents(&["null"]),
        dynamic(b"null"),
        manually_tracked("{}").map(read),
        named(b"{\"number\":42} trailing").map(read),
        borrowed_temporary(b"{\"number\":42} trailing").map(read),
        finished_through_original(b"{\"number\":42} trailing").map(read),
        finished_through_borrow(b"{\"number\":42} trailing").map(read),
        complete(b"{\"number\":42} trailing").map(read),
        sequence(b"{\"number\":1}{\"number\":2}"),
        successive(b"{\"number\":1}{\"number\":2}", 2),
        keyword("READY"),
        keyword("FINISHED"),
        keyword(r#"//~ this_is_program_input"#),
        keyword_json("null"),
        scalar_record("unknown").map(read),
        empty_map().map(read),
        keyed(443).map(read),
        empty_sequence(),
        indexed(443),
        missing().map(|held| held.map(read)),
        custom_unit("Unit"),
    ));
}
