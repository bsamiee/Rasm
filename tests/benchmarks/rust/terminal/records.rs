use serde::{Deserialize, Serialize};

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Dimension<S> {
    height: usize,
    unit: S,
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record<S> {
    id: usize,
    label: S,
    dimension: Dimension<S>,
}

impl Record<&'static str> {
    #[must_use]
    pub const fn new(id: usize) -> Self {
        const LABELS: [&str; 4] = ["梁", "سطح", "עמוד", "床,\"slab\""];
        Self { id, label: LABELS[id % LABELS.len()], dimension: Dimension { height: 100 + id % 997, unit: "mm" } }
    }
}

impl<S> Record<S> {
    #[must_use]
    pub fn agrees(&self, id: usize) -> bool
    where S: AsRef<str> {
        Record { id: self.id, label: self.label.as_ref(), dimension: Dimension { height: self.dimension.height, unit: self.dimension.unit.as_ref() } } == Record::new(id)
    }
}
