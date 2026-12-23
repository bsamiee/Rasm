#![cfg_attr(dylint_lib = "taraz", allow(empty_string_default, forwarding_function, single_reader, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use core::ops::Index;

use schemars::Schema;
use serde::Deserialize;
use serde_json::{Deserializer, Map, Value, json};
use serde_path_to_error::{Error, deserialize};

// --- [VALUES] --------------------------------------------------------------------------

const NAME: &str = "name";

// --- [TYPES] ---------------------------------------------------------------------------

struct Carrier<'meta>(&'meta Map<String, Value>);

impl Index<&str> for Carrier<'_> {
    type Output = str;

    fn index(&self, index: &str) -> &str { self.0.get(index).and_then(Value::as_str).unwrap_or_default() }
}

#[derive(Debug, thiserror::Error)]
enum FixtureError {
    #[error("cannot decode the document")]
    Decode(#[from] Error<serde_json::Error>),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

struct Flags<'meta>(&'meta Map<String, Value>);

impl Index<&str> for Flags<'_> {
    type Output = bool;

    fn index(&self, index: &str) -> &bool { if let Some(Value::Bool(flag)) = self.0.get(index) { flag } else { &false } }
}

#[derive(Debug, Deserialize)]
struct Tool {
    name: String,
    size: u64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SERIALIZATION]

fn counts(text: &str) -> Result<Vec<u32>, FixtureError> {
    let mut input = Deserializer::from_str(text);
    let parsed = deserialize(&mut input)?;
    input.end()?;
    Ok(parsed)
}

fn listed(text: &str) -> Result<Vec<Value>, FixtureError> {
    let mut input = Deserializer::from_str(text);
    let documents = deserialize(&mut input)?;
    input.end()?;
    Ok(documents)
}

fn streamed(text: &str) -> Option<Result<Value, serde_json::Error>> { Deserializer::from_str(text).into_iter::<Value>().next() }

fn tool_name(text: &str) -> Result<Option<String>, FixtureError> {
    let mut input = Deserializer::from_str(text);
    let document: Value = deserialize(&mut input)?;
    input.end()?;
    //~vv untyped_json_access
    //~v untyped_json_access
    Ok(document.get("name").and_then(Value::as_str).map(str::to_owned))
}

fn tool_size(bytes: &[u8]) -> Result<u64, FixtureError> {
    let mut input = Deserializer::from_slice(bytes);
    let document = deserialize::<_, Value>(&mut input)?;
    input.end()?;
    //~vv untyped_json_access
    //~v untyped_json_access
    Ok(document["size"]["bytes"].as_u64().unwrap_or_default())
}

fn typed(text: &str) -> Result<Tool, FixtureError> {
    let mut input = Deserializer::from_str(text);
    let tool = deserialize(&mut input)?;
    input.end()?;
    Ok(tool)
}

fn rendered(counts: &[u32]) -> Result<String, serde_json::Error> { serde_json::to_string(counts) }

// --- [DOCUMENTS]

fn constant_name(object: &Map<String, Value>) -> Option<&Value> { Map::get(object, NAME) } //~ untyped_json_access

fn keyed<'document>(object: &'document Map<String, Value>, key: &str) -> Option<&'document str> { object.get(key).and_then(Value::as_str) } //~ untyped_json_access

fn member<'document>(object: &'document Map<String, Value>, key: &str) -> Option<&'document Value> { object.get(key) }

fn object_keys(document: Value) -> Result<Vec<String>, Error<serde_json::Error>> {
    let object = deserialize::<_, Map<String, Value>>(document)?;
    Ok(object.keys().cloned().collect())
}

fn object_name(object: &Map<String, Value>) -> Option<&Value> { object.get("name") } //~ untyped_json_access

//~v untyped_json_access
fn picked<'document>(object: &'document Map<String, Value>, keys: &[&str]) -> Vec<&'document str> { keys.iter().copied().filter_map(|key| object.get(key).and_then(Value::as_str)).collect() }

fn bound_key(document: &Value) -> Option<&Value> {
    let key = "name";
    //~v untyped_json_access
    document.get(key)
}

fn composite(document: &Value) -> bool { document.is_array() || document.is_object() }

fn document_title(document: &Value) -> Option<&str> {
    //~vv untyped_json_access
    //~v untyped_json_access
    document["title"].as_str()
}

fn first(document: &Value) -> Option<&Value> { document.pointer("/items/0") } //~ untyped_json_access

fn head(documents: &[Value]) -> Option<&Value> { documents.first() }

fn indirect_key(document: &Value) -> Option<&Value> { document.get(transformed("name")) }

fn transformed(key: &str) -> String { format!("prefix-{key}") }

fn nested<'document>(document: &'document Value, key: &str) -> Option<&'document Value> { document.get(key) }

fn textual(document: &Value) -> Option<&str> { if let Value::String(text) = document { Some(text) } else { None } } //~ untyped_json_access

fn built(name: &str) -> Value { json!({ "name": name }) }

fn empty_object() -> Map<String, Value> { Map::with_capacity(1) }

fn forwarded(meta: &mut Map<String, Value>) { meta.retain(|key, _| !key.starts_with("io.")); }

fn renamed(object: &mut Map<String, Value>) -> Option<Value> { object.insert("name".to_owned(), Value::Null) }

fn taken(document: &mut Value) -> Value { document.take() }

// --- [SCHEMA]

fn schema_title(schema: &Schema) -> Option<&str> { schema.as_value()["title"].as_str() }

fn variants(schema: &mut Schema) -> Option<&mut Vec<Value>> {
    match schema.get_mut("oneOf") {
        Some(Value::Array(forms)) => Some(forms),
        _ => None,
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let run = || -> Result<(), FixtureError> {
        let text = r#"{"name": "tool", "size": 3}"#;
        let tool = typed(text)?;
        tool_name(text)?;
        tool_size(text.as_bytes())?;
        object_keys(built(&tool.name))?;
        let mut object = empty_object();
        let mut document = built(&tool.name);
        black_box((variants, schema_title, document_title));
        object_name(&object);
        constant_name(&object);
        renamed(&mut object);
        member(&object, &tool.name);
        forwarded(&mut object);
        first(&document);
        textual(&document);
        nested(&document, &tool.name);
        keyed(&object, &tool.name);
        picked(&object, &[NAME]);
        black_box(&(&Carrier(&object)[NAME], Flags(&object)[NAME]));
        streamed(text).transpose()?;
        head(&listed(&serde_json::to_string(&[tool.size])?)?);
        black_box((bound_key(&document), indirect_key(&document), composite(&document)));
        taken(&mut document);
        rendered(&counts("[1, 2]")?)?;
        Ok(())
    };
    black_box(&(run(), NAME));
}
