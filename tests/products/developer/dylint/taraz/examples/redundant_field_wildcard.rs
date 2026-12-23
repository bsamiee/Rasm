use core::hint::black_box;

// --- [TYPES] ---------------------------------------------------------------------------

struct Point {
    x: i32,
    y: i32,
    z: i32,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fn grounded(point: &Point) -> bool { matches!(point, Point { z: 0, .. }) }

const fn level(point: &Point) -> bool { matches!(point, Point { z: 0, y: _, .. }) } //~ redundant_field_wildcard fix ["y: _, ", ""]

const fn pinned(point: &Point) -> bool { matches!(point, Point { x: 0, y: 0, z: _ }) }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let point = Point { x: 0, y: 1, z: 0 };
    black_box((level(&point), grounded(&point), pinned(&point)));
}
