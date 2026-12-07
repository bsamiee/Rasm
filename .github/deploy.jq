include "format";

# --- [CONSTANTS] ------------------------------------------------------------------------

def task: "@rasm/infra:deploy";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def reasons: .affected[task] // [];

def verdict: "affected=\($ENV.NX_BASE == "" or reasons != [])";

def plan:
    reasons as $why
    | $ENV as {NX_BASE: $base, GITHUB_SHA: $head}
    | "[`\($base[:7])...\($head[:7])`](\($ENV.GITHUB_SERVER_URL)/\($ENV.GITHUB_REPOSITORY)/compare/\($base)...\($head))" as $range
    | "### [DEPLOY_PLAN]", "",
      if $base == "" then "No green Deploy push run precedes `\($head[:7])`, and `deploy` runs."
      elif $why == [] then "Changes in \($range) leave `\(task)` unaffected, and `deploy` skips."
      else "Changes in \($range) affect `\(task)` (\($why | group_by(.kind) | map("`\(.[0].kind)` \(length)") | join(", "))), and `deploy` runs." end;

def reason_lines:
    reasons
    | select(. != [])
    | "::group::Nx reasons for \(task) (\(length))", (.[] | "\(.kind): \([.file, .package, .ecosystem, .producer | strings] | join(", "))"), "::endgroup::";

# --- [UPDATES]

def updates($stacks):
    (INDEX($stacks[]; .name) | map_values(.url)) as $urls
    | map(select(.environment["ci.build.id"] == $ENV.GITHUB_RUN_ID))
    | "### [DEPLOY]", "",
      if . == [] then "Pulumi Cloud recorded no update from run `\($ENV.GITHUB_RUN_ID)`."
      else "Pulumi Cloud recorded updates from run `\($ENV.GITHUB_RUN_ID)`:", "",
          (map({
              stack: "`\(.stack | split("/") | last)`",
              result,
              changes: ((.resourceChanges // {}) | to_entries | sort_by(.key == "same") | map("\(.value) \(.key)") | join(", ") | if . == "" then "None" end),
              duration: (if .endTime then (.endTime | epoch) - (.startTime | epoch) | duration else "None" end),
              update: "[\(.version)](\($urls[.stack])/updates/\(.version))"
          }) | table({duration: "-:"})) end;
