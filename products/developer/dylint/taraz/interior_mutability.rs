// --- [COMPOSITION] ---------------------------------------------------------------------

mod interior_mutable_static;
mod needless_cell;

rules! { Passes<'tcx>; interior_mutable_static<'tcx>, needless_cell }
