# --- [OPERATIONS] -----------------------------------------------------------------------

def implicit_library:
    del(.libraries, .function_descriptors.library_function_descriptors[]?.library)
    | (.. | strings | select(test("^(file|lib):.*#"))) |= sub("^[^#]*#"; "#");

def scoped($index):
    [.function_descriptors[]?[]?.label] | map({key: ., value: "\($index)_\(.)"}) | from_entries;

def references($labels):
    def named: $labels[.] // ($labels[ltrimstr("fnd:")] | values | "fnd:\(.)") // .;
    (.. | objects | keys_unsorted[] as $key | select($key | endswith("function_descriptor")) | .[$key] | strings) |= named
    | (.. | objects | .function_descriptors? | arrays | .[] | strings) |= named;

def merged:
    if .[0] | type == "array" then add | unique
    elif .[0] | type == "object" then [.[] | to_entries[]] | group_by(.key) | map({key: .[0].key, value: map(.value) | merged}) | from_entries
    else .[0] end;

# --- [ENTRY_POINT] ----------------------------------------------------------------------

map(implicit_library) | unique | to_entries | map(.key as $index | .value
    | scoped($index) as $labels
    | (.function_descriptors[]?[]?.label) |= $labels[.]
    | references($labels))
| merged
