// --- [COMPOSITION] ---------------------------------------------------------------------

mod manual_deref_pattern;
mod matching;
mod undestructured_closure_parameter;
mod wildcard_workspace_enum_match_arm;

rules! { Passes; manual_deref_pattern, matching, undestructured_closure_parameter, wildcard_workspace_enum_match_arm }
