use core::hint::black_box;
use core::ops::{Deref, DerefMut};
use std::sync::Arc;

// --- [TYPES] ---------------------------------------------------------------------------

struct Columns {
    names: Vec<String>,
    offset: usize,
}

impl Deref for Columns {
    type Target = [String];

    fn deref(&self) -> &Self::Target { &self.names[self.offset..] }
}

#[derive(Debug, Default)]
pub struct Exported(Vec<u8>);

impl Deref for Exported {
    type Target = Vec<u8>;

    fn deref(&self) -> &Self::Target { &self.0 }
}

#[derive(Debug, Default)]
struct Names(Vec<String>);

impl Deref for Names {
    type Target = Vec<String>;

    fn deref(&self) -> &Self::Target { &self.0 }
}

impl DerefMut for Names {
    fn deref_mut(&mut self) -> &mut Self::Target { &mut self.0 }
}

#[derive(Debug, Default, derive_more::Deref)]
struct Scores(Vec<u32>);

#[derive(derive_more::Deref)]
#[deref(forward)]
struct Selected(Columns);

#[derive(Debug)]
struct Shared(Arc<str>);

impl Deref for Shared {
    type Target = Arc<str>;

    fn deref(&self) -> &Self::Target { &self.0 }
}

#[derive(Debug, Default)]
struct Tracked(Vec<u8>);

impl Deref for Tracked {
    type Target = Vec<u8>;

    fn deref(&self) -> &Self::Target { &self.0 }
}

impl Drop for Tracked {
    fn drop(&mut self) { self.0.clear(); }
}

#[derive(Debug)]
struct Qualified(String);

//~v manual_reference_impl
impl AsRef<str> for Qualified {
    fn as_ref(&self) -> &str { AsRef::as_ref(&self.0) }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let mut names = Names::default();
    names.push(String::from("name"));
    black_box(&(
        names.len(),
        Scores::default().len(),
        Shared(Arc::from("shared")).len(),
        Qualified(String::from("qualified")).as_ref().len(),
        Tracked::default().len(),
        Exported::default().len(),
        Selected(Columns { names: vec![String::from("one"), String::from("two")], offset: 1 }).len(),
    ));
}
