// --- [COMPOSITION] ---------------------------------------------------------------------

mod manual_anonymous_impl;
mod manual_argument_parsing;
mod manual_default_field_values;
mod manual_drop_guard;
mod manual_partition;
mod manual_slice_as_array;
mod manual_type_changing_struct_update;
mod manual_upcast;
mod rewrites;

rules! { Passes<'tcx>;
    manual_anonymous_impl<'tcx>,
    manual_argument_parsing,
    manual_default_field_values,
    manual_drop_guard,
    manual_partition,
    manual_slice_as_array,
    manual_type_changing_struct_update,
    manual_upcast,
    rewrites,
}
