import "nx" as $nx {search: "./.."};

# --- [TEXT] -----------------------------------------------------------------------------

def count($noun): "\(.) \($noun)\({"1": ""}[tostring] // "s")";

def duration:
    if . > 0 and . < 1 then "\(. * 10 | ceil / 10)s" else round
    | [[. / 3600, "h"], [. % 3600 / 60, "m"], [. % 60, "s"] | .[0] |= floor | select(.[0] > 0) | "\(.[0])\(.[1])"][:2]
    | join(" ")
    | select(. != "") // "0s" end;

def size: [., 0] | until(.[0] < 1000 or .[1] == 3; [.[0] / 1000, .[1] + 1]) | "\(.[0] * 10 | round / 10) \(["B", "KB", "MB", "GB"][.[1]])";

def names($most): (.[:$most] | join(", ")) + ((length - $most | select(. > 0) | " and \(.) more") // "");

def repository_url: "\($ENV.GITHUB_SERVER_URL)/\($ENV.GITHUB_REPOSITORY)";

def release_link: "[`\(.)`](\(repository_url)/releases/tag/\(@uri))";

def html_code: "<code>\(@html)</code>";

def outcome: "### \(.)", "";

def table($right; rows):
    [rows] | select(. != [])
    | (.[0] | keys_unsorted) as $columns
    | ("| \($columns | join(" | ")) |"),
        ("|\($columns | map(if IN($right[]) then "--:" else ":--" end) | join("|"))|"),
        (.[] | "| \([.[$columns[]] | tostring | gsub("\\|"; "\\|") | gsub("\n"; " ")] | join(" | ")) |"),
        "";

def fold($label; $answer; $open; body): "<details\({"true": " open"}[$open | tostring] // "")>", "<summary><b>\($label)</b> &nbsp; \($answer)</summary>", "", body, "</details>", "";

# --- [DEPLOY] ---------------------------------------------------------------------------

def deployed($history; $run_id):
    (first(.[] | select(.id == $run_id)) // error("Current Deploy run missing from workflow history")) as $current
    # Older pushes covered code and older Doppler runs covered apps. Current applies cover both.
    | INDEX($history | to_entries[]; .value) as $ancestors
    | map(select(.conclusion == "success" and $ancestors[.head_sha] != null)) as $successful
    | ($successful | map(select(.event == "push" or .display_title == $current.display_title)) | min_by($ancestors[.head_sha].key)) as $base
    | if $base == null then "commit="
      else ($successful | map(select(.event == "repository_dispatch" or .display_title == $current.display_title)) | max_by(.run_number)) as $synced
      | "commit=\($base.head_sha)", "secrets=\(any(.[]; .event == "repository_dispatch" and ($synced == null or .run_number > $synced.run_number)))"
      end;

def disable_for($nx_plugins): [$nx::nx[0].plugins[] | (strings // .plugin) | scan("^(?:@[^/]+/)?nx-(.+)$")[]] | unique - ["workspace"] - $nx_plugins | join(",");

def stacks($program):
    "projects=\(join(","))", (.[] | select(. == $program) | "infra=\(.)"), "apps=\(. - [$program] | join(","))", "title=Preview \(length | count("stack"))";

def stack_summary($projects):
    map(.project) as $reached
    | if $projects == [] then "### No affected stacks"
    else "### Stacks", "",
        table(["Time"]; (.[] | {
            Stack: "`\(.stack)`",
            Project: .project,
            Result: (if .result == "failed" then "Failed" else {"preview": "Previewed", "up": "Applied", "destroy": "Destroyed"}[.operation] end),
            Changes: (.summary.resourceChanges // {} | to_entries | map("\(.value) \(.key)") | join(", ")),
            Time: ((.summary.durationSeconds | values | duration) // ""),
            Pulumi: (if .url then "[Open](\(.url))" else "" end)
        }), (($projects - $reached)[] | {Stack: "", Project: ., Result: "No stack result", Changes: "", Time: "", Pulumi: ""}))
    end;

# --- [RELEASE] --------------------------------------------------------------------------

def version_summary($commit):
    if $commit == "" then
        (if . == [] then "No version changes" else "Dry run · \(length | count("new version"))" end | outcome),
        (select(. != [])
            | fold("Versions"; map("\(.project | html_code) \(.next)") | names(3); length <= 3;
                table([]; .[] | {Project: "`\(.project)`", Current: (.current // "First release"), Next: .next})))
    else
        (if . == [] then "Every release is already published" else "\(length | count("release")) tagged at `\($commit[:7])`" end | outcome),
        (select(. != [])
            | fold("Delivery"; "\(map(.tag | html_code) | names(3)) · by \(map(.job) | unique | map(html_code) | join(", "))"; length <= 3;
                table([]; .[] | {
                    Release: (.tag | release_link),
                    Job: "`\(.job)`",
                    Delivers: ([(select(.attach) | "Archive"), (select(.publish) | "Package"), (select(.retained) | "Retained build")] | join(", ") | select(. != "") // "Release notes")
                })))
    end;

def release_summary($attestation):
    [.[].assets[]] as $assets
    | ([(length | count("release")) + " published", ($assets | length | count("asset")), ($assets | select(. != []) | map(.size) | add | size)] | join(" · ") | outcome),
        fold("Assets"; [($assets | map(.name | html_code) | names(3) | select(. != "") // "No assets"), ($attestation | select(. != "") | "<a href=\"\(.)\">digests attested</a>")] | join(" · "); length <= 3;
            table(["Size"]; .[] | .tagName as $tag | (.assets[] // {}) | {
                Release: ($tag | release_link),
                Asset: ((.name | values | "`\(.)`") // "None"),
                Size: ((.size | values | size) // ""),
                "SHA-256": ((.digest | values | ltrimstr("sha256:") | "`\(.[:12])`") // "")
            }));

def checksums: .[].assets[] | select(.digest | strings | startswith("sha256:")) | "\(.digest | ltrimstr("sha256:"))  \(.name)";

def retained_packages($name):
    .artifacts
    | (arrays // error("Missing artifact list"))
    | (select(length == 0) | "status=missing")
        // (select(length == 1 and .[0].expired == false and .[0].name == $name) | "status=found")
        // error("Expected one unexpired archive of retained packages");

def credentials: [$ENV.CREDENTIALS | fromjson | .[] | select($ENV[.] | length == 0)] | select(. != []) | error("Publishing requires \(join(", "))");
