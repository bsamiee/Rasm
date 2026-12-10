include "format";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def task: "@rasm/infra:deploy";

def verdict: "affected=\(. == null or .affected[task] != null)";

def plan($base; $head; $repository):
    "### [DEPLOY_PLAN]", "",
    (nulls | "No green Deploy push run precedes `\($head[:7])`, and `deploy` runs.")
    // ((.affected[task] | values | [(group_by(.kind)[] | "`\(.[0].kind)` \(length)") // "no recorded reason"] | "affect `\(task)` (\(join(", "))), and `deploy` runs.") // "leave `\(task)` unaffected, and `deploy` skips."
        | "Changes in [`\($base[:7])...\($head[:7])`](\($repository)/compare/\($base)...\($head)) \(.)");

def reason_lines:
    .affected[task] | values | "::group::Nx reasons for \(task) (\(length))", (.[] | "\(.kind): \([.file, .package, .ecosystem, .producer | strings] | join(", "))"), "::endgroup::";

# --- [UPDATES]

def updates($run):
    "### [DEPLOY]", "",
    (map(select(.environment["ci.build.id"] == $run) | {
        stack: "`\(.stack | split("/") | last)`",
        result,
        changes: ([(.resourceChanges | objects | to_entries | sort_by(.key == "same")[] | "\(.value) \(.key)") // "None"] | join(", ")),
        duration: (((.endTime | values | epoch) - (.startTime | epoch) | duration) // "None"),
        update: "[\(.version)](\(.url)/updates/\(.version))"
    }) | select(. != []) | "Pulumi Cloud recorded updates from run `\($run)`:", "", table({duration: "-:"}))
    // "Pulumi Cloud recorded no update from run `\($run)`.";
