include "format";

# --- [CONSTANTS] ------------------------------------------------------------------------

def pattern: "^(infra/|libs/typescript/(data/errors|system/process|web/hosting)/|package\\.json$|pnpm-workspace\\.yaml$|pnpm-lock\\.yaml$|\\.config/xcode/sparkle\\.xcconfig$|\\.github/(workflows/deploy\\.yml|deploy\\.jq)$)";

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PLAN]

def matched: arrays | map(select(test(pattern))) | select(length > 0);

def verdict: "affected=\(. == null or any(matched; .))";

def plan($base; $head; $repository):
    "[`\($base[:7])...\($head[:7])`](\($repository)/compare/\($base)...\($head))" as $range
    | "### [DEPLOY_PLAN]", "",
      (nulls | "No green Deploy push run precedes `\($head[:7])`, and `deploy` runs.")
      // (matched | "Changes in \($range) match deploy paths (\(length) file\(if length == 1 then "" else "s" end)), and `deploy` runs.")
      // "Changes in \($range) match no deploy paths, and `deploy` skips.";

def reason_lines:
    matched
    | "::group::Matched deploy paths (\(length))", .[], "::endgroup::";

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
