use core::hint::black_box;
use core::pin::Pin;

// --- [OPERATIONS] ----------------------------------------------------------------------

//~v undestructured_closure_parameter destructure it as `&value`
fn borrowed(values: &[Pin<&u32>]) -> Vec<u32> { values.iter().map(|value| **value + 1).collect() }

fn boxed(values: Vec<Box<u32>>) -> Vec<u32> { values.into_iter().map(|value| *value + 1).collect() }

fn pinned(values: [Pin<&u32>; 2]) -> [u32; 2] { values.map(|value| *value + 1) }

//~v undestructured_closure_parameter destructure it as `&[earlier, later]`
fn adjacent(days: &[u32]) -> bool { days.array_windows().all(|[earlier, later]| earlier.strict_add(1) == *later) }

fn successive(days: &[(u32, u8)]) -> bool { days.array_windows().all(|[(earlier, _), (later, _)]| earlier.strict_add(1) == *later) }

fn colored(groups: &[(u32, Vec<u32>)]) -> Vec<(u32, u32)> {
    //~v undestructured_closure_parameter destructure it as `&part`
    groups.iter().flat_map(|(color, parts)| parts.iter().map(move |part| (*part, *color))).collect()
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let (first, second) = (1_u32, 2_u32);
    black_box((pinned([Pin::new(&first), Pin::new(&second)]), boxed(vec![Box::new(first)]), borrowed(&[Pin::new(&second)])));
    black_box((successive(&[(first, 0), (second, 1)]), adjacent(&[first, second]), colored(&[(first, vec![second])])));
}
