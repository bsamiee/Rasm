#![cfg_attr(dylint_lib = "taraz", allow(discarded_error, forwarding_function, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;

use rmcp::ErrorData;
use rmcp::model::ContentBlock;
use serde::Serialize;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Serialize)]
struct Port {
    number: u16,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bound(port: &Port) -> Result<ContentBlock, serde_json::Error> {
    let text = serde_json::to_string(port)?;
    Ok(ContentBlock::text(text))
}

fn changed(port: &Port) -> ContentBlock { ContentBlock::text(serde_json::to_string(port).map(|_| String::from("other")).unwrap_or_default()) }

fn defaulted(port: &Port) -> ContentBlock { ContentBlock::text(serde_json::to_string(port).unwrap_or_default()) }

fn direct(port: &Port) -> Result<ContentBlock, ErrorData> { ContentBlock::json(port) }

fn pretty(port: &Port) -> Result<ContentBlock, serde_json::Error> { Ok(ContentBlock::text(serde_json::to_string_pretty(port)?)) }

fn rendered(port: &Port) -> ContentBlock { ContentBlock::text(port.number.to_string()) }

fn tried(port: &Port) -> Result<ContentBlock, serde_json::Error> { Ok(ContentBlock::text(serde_json::to_string(port)?)) }

fn amended(port: &Port) -> Result<Vec<u8>, serde_json::Error> { serde_json::to_string(port).map(|text| format!("{text}\n").into_bytes()) }

//~v manual_serialization fix ["String::into_bytes(serde_json::to_string(port)?)", "serde_json::to_vec(port)?"]
fn copied(port: &Port) -> Result<Vec<u8>, serde_json::Error> { Ok(String::into_bytes(serde_json::to_string(port)?)) }

//~v manual_serialization fix ["serde_json::to_string(port).map(String::into_bytes)", "serde_json::to_vec(port)"]
fn encoded(port: &Port) -> Result<Vec<u8>, serde_json::Error> { serde_json::to_string(port).map(String::into_bytes) }

//~v manual_serialization fix ["serde_json::to_string_pretty(port)?.into_bytes()", "serde_json::to_vec_pretty(port)?"]
fn indented(port: &Port) -> Result<Vec<u8>, serde_json::Error> { Ok(serde_json::to_string_pretty(port)?.into_bytes()) }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box(&(tried, bound, defaulted, pretty, direct, rendered, changed, encoded, indented, copied, amended)); }
