include "format";

# --- [CONSTANTS] ------------------------------------------------------------------------

def task: "@rasm/infra:deploy";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def reasons: .affected[task] | select(length > 0);

def verdict: "affected=\(. == null or any(reasons; .))";

def plan($base; $head; $repository):
    "[`\($base[:7])...\($head[:7])`](\($repository)/compare/\($base)...\($head))" as $range
    | "### [DEPLOY_PLAN]", "",
      (nulls | "No green Deploy push run precedes `\($head[:7])`, and `deploy` runs.")
      // (reasons | "Changes in \($range) affect `\(task)` (\(group_by(.kind) | map("`\(.[0].kind)` \(length)") | join(", "))), and `deploy` runs.")
      // "Changes in \($range) leave `\(task)` unaffected, and `deploy` skips.";

def reason_lines:
    reasons
    | "::group::Nx reasons for \(task) (\(length))", (.[] | "\(.kind): \([.file, .package, .ecosystem, .producer | strings] | join(", "))"), "::endgroup::";

# --- [UPDATES]

def updates($stacks; $run):
    [JOIN(INDEX($stacks[]; .name); .[] | select(.environment["ci.build.id"] == $run); .stack; .[1] + .[0] | {
        stack: "`\(.stack | split("/") | last)`",
        result,
        changes: ((.resourceChanges | select(length > 0) | to_entries | sort_by(.key == "same") | map("\(.value) \(.key)") | join(", ")) // "None"),
        duration: ((select(.endTime) | (.endTime | epoch) - (.startTime | epoch) | duration) // "None"),
        update: "[\(.version)](\(.url)/updates/\(.version))"
    })]
    | "### [DEPLOY]", "",
      (select(length > 0) | "Pulumi Cloud recorded updates from run `\($run)`:", "", table({duration: "-:"}))
      // "Pulumi Cloud recorded no update from run `\($run)`.";
