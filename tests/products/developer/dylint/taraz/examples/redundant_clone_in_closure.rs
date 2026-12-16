#![cfg_attr(dylint_lib = "taraz", allow(statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::cell::Cell;
use core::hint::black_box;
use core::num::ParseIntError;

use futures::executor::block_on;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
struct Lease(String);

impl Drop for Lease {
    fn drop(&mut self) { black_box(&self.0); }
}

struct ObservedClone<'a> {
    value: u32,
    copies: &'a Cell<u32>,
}

impl Clone for ObservedClone<'_> {
    fn clone(&self) -> Self {
        self.copies.set(self.copies.get().strict_add(1));
        Self { ..*self }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[error("cannot read a port from {path}")]
struct ReadError {
    path: String,
    source: ParseIntError,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn mapped(path: String, text: &str) -> Result<u16, ReadError> { text.parse().map_err(|source| ReadError { path: path.clone(), source }) } //~ redundant_clone_in_closure

fn fallback(name: String, given: Option<String>) -> Option<String> { given.or_else(|| Some(name.clone())) } //~ redundant_clone_in_closure

fn deferred(name: String) -> String { block_on(async { name.clone() }) } //~ redundant_clone_in_closure

fn owned(name: String, given: Option<String>) -> Option<String> { given.or_else(|| Some(name.to_owned())) } //~ redundant_clone_in_closure

//~v qualified_clone
fn called(name: String, given: Option<String>) -> Option<String> { given.or_else(|| Some(Clone::clone(&name))) } //~ redundant_clone_in_closure

async fn awaited(name: String, given: Option<String>) -> Option<String> { given.or_else(|| Some(name.clone())) }

fn copied(port: u16, given: Option<u16>) -> Option<u16> { given.or_else(|| Some(port.clone())) }

fn leased(lease: Lease, given: Option<Lease>) -> Lease { given.unwrap_or_else(|| lease.clone()) }

fn observed<'a>(value: ObservedClone<'a>, given: Option<ObservedClone<'a>>) -> ObservedClone<'a> { given.unwrap_or_else(|| value.clone()) }

fn reused(path: String, text: &str) -> (Result<u16, ReadError>, usize) {
    let parsed = text.parse().map_err(|source| ReadError { path: path.clone(), source });
    (parsed, path.len())
}

fn aliased(name: String, given: Option<String>) -> (Option<String>, usize) {
    let alias = name.as_str();
    let result = given.or_else(|| Some(name.clone()));
    (result, alias.len())
}

fn repeated(name: &str, items: &[u8]) -> Vec<String> {
    let owned = name.to_owned();
    items.iter().map(|_| owned.clone()).collect()
}

fn moved(path: String, text: &str) -> Result<u16, ReadError> { text.parse().map_err(move |source| ReadError { path: path.clone(), source }) }

fn borrowed(path: &String, text: &str) -> Result<u16, ReadError> { text.parse().map_err(|source| ReadError { path: path.clone(), source }) }

fn looped(name: String, givens: Vec<Option<String>>) -> Vec<Option<String>> {
    let mut found = Vec::new();
    for given in givens {
        found.push(given.or_else(|| Some(name.clone())));
    }
    found
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() {
    let path = String::from("ports.txt");
    black_box(&(
        mapped(path.clone(), "80"),
        fallback(String::from("default"), None),
        deferred(String::from("task")),
        owned(String::from("owned"), None),
        called(String::from("called"), None),
        block_on(awaited(String::from("awaited"), None)),
        copied(80, None),
        leased(Lease(String::from("lease")), None).0.len(),
        reused(path.clone(), "81"),
        aliased(String::from("alias"), None),
        repeated("item", &[1, 2]),
        moved(path.clone(), "82"),
        borrowed(&path, "83"),
        looped(String::from("each"), vec![None, None]),
    ));
    let copies = Cell::new(0);
    black_box((observed(ObservedClone { value: 1, copies: &copies }, None).value, copies.get()));
}
