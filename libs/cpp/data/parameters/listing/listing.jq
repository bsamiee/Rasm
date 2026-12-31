# --- [VALUES] ---------------------------------------------------------------------------

def claimed: [];
def exported: {functions: [], records: []};

# --- [OPERATIONS] -----------------------------------------------------------------------

def joined: false;

def selection($book): {listed: [.records | to_entries[] | select(any(.value.fields[]; (.notes | del(.slot)) != {})) | .key],
    package: (.records | keys), choices: (.enumerations | keys), looks: (.records | keys)};

def stated($book; $name): {};
def extended($book): {};
