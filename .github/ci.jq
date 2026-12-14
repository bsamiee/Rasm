import "nx" as $nx {search: "./.."};

# --- [TEXT] -----------------------------------------------------------------------------

def count($noun): "\(.) \($noun)\({"1": ""}[tostring] // "s")";

def duration:
    if . > 0 and . < 1 then "\(. * 10 | ceil / 10)s" else round
    | [[. / 3600, "h"], [. % 3600 / 60, "m"], [. % 60, "s"] | .[0] |= floor | select(.[0] > 0) | "\(.[0])\(.[1])"][:2]
    | join(" ")
    | select(. != "") // "0s" end;

def size: [., 0] | until(.[0] < 1000 or .[1] == 3; [.[0] / 1000, .[1] + 1]) | "\(.[0] * 10 | round / 10) \(["B", "KB", "MB", "GB"][.[1]])";

def seconds: (.[:19] + "Z" | fromdate) + ("0" + .[19:23] | tonumber);

def pad($width): . + ((" " * ($width - length)) // "");

def lpad($width): ((" " * ($width - length)) // "") + .;

def unstyled: gsub("\u001b\\[[0-9;]*m"; "");

def stripped: sub("^\\s+"; "") | sub("\\s+$"; "");

# Names past the limit become a count, so a line reads the same with 3 tasks or 300
def either: if length < 3 then join(" or ") else "\(.[:-1] | join(", ")), or \(.[-1])" end;

def names($most): (.[:$most] | join(", ")) + ((length - $most | select(. > 0) | " and \(.) more") // "");

# --- [LINKS] ----------------------------------------------------------------------------

def repository_url: "\($ENV.GITHUB_SERVER_URL)/\($ENV.GITHUB_REPOSITORY)";

def job_url: "\(repository_url)/actions/runs/\($ENV.GITHUB_RUN_ID)/job/\($ENV.JOB_ID)";

def commit_link: "[`\(.[:7])`](\(repository_url)/commit/\(.))";

def comparison_link: "[`\($ENV.NX_BASE[:7])...\($ENV.NX_HEAD[:7])`](\(repository_url)/compare/\($ENV.NX_BASE)...\($ENV.NX_HEAD))";

def place: "\(.file | split("/") | last):\(.line)";

def source_link: "[`\(place)`](\(repository_url)/blob/\($ENV.SOURCE_SHA // $ENV.GITHUB_SHA)/\(.file | split("/") | map(@uri) | join("/"))#L\(.line))";

def release_link: "[`\(.)`](\(repository_url)/releases/tag/\(@uri))";

# --- [MARKS] ----------------------------------------------------------------------------

# Each task state keeps one color from GitHub's palette, as math color in summaries and ANSI in logs
def parts: [
    {state: "failed", hex: "#f85149", ansi: 31},
    {state: "skipped", hex: "#9198a1", ansi: 37},
    {state: "passed", hex: "#3fb950", ansi: 32},
    {state: "cached", hex: "#59636e", ansi: 90}
];

def math($state): (parts[] | select(.state == $state).hex) as $hex | "$\\color{\($hex)}{\\textsf{\(.)}}$";

def ansi($state): (parts[] | select(.state == $state).ansi) as $code | "\u001b[\($code)m\(.)\u001b[39m";

def dim_ansi: "\u001b[2m\(.)\u001b[22m";

# Splits a fixed width among the states present by share, each keeping one cell so a single failure in hundreds stays visible
def segments($cells):
    map(select(.count > 0)) | select(. != [])
    | (map(.count) | add) as $total
    | map(.cells = ([1, (.count * $cells / $total | round)] | max))
    | (map(.cells) | add) as $drawn
    | .[map(.cells) | indices(max)[0]].cells -= $drawn - $cells;

# MathJax draws the bar as one run of rules 20em wide, and the counts beside it read alone where math does not render
def math_bar: segments(80) | "$\(map("\\color{\(.hex)}{\\rule{\(.cells / 4)em}{0.5em}}") | join(""))$";

def ansi_bar: segments(40) | map(. as {$state} | "━" * .cells | ansi($state)) | join("");

def counts: map(select(.count > 0) | "\(.count) \(.state)") | join(" · ");

def ansi_counts: map(select(.count > 0) | . as {$state} | "\(.count) \(.state)" | ansi($state)) | join(" · ");

def percent: if . > 0 and . < 1 then "<1%" else "\(round)%" end;

# --- [TASKS] ----------------------------------------------------------------------------

def disable_for($nx_plugins):
    [$nx::nx[0].plugins[] | (strings // .plugin) | select(startswith("@rasm/nx-")) | ltrimstr("@rasm/nx-")] | unique - ["workspace"] - $nx_plugins | join(",");

def qualified($selection):
    ($ENV.JOB_PLATFORM // error("Missing job platform")) as $platform
    | (.metadata + {name: [.name], host: [.metadata.host], hosted: [.metadata.host != null]}) as $facts
    | def matches: IN($facts[.key][]?; .value[]);
    (($selection.require // {}) + (($ENV.ENGINE | values | {engines: [.]}) // {})) as $require
    | IN($platform; (.metadata.platforms // [$platform])[])
    and all($selection.reject // {} | to_entries[]; matches | not)
    and all($require | to_entries[]; matches);

# Newest commit where a push run passed the named check, a matrix job's rows named after it included
def last_pass($job):
    first(.data.repository.object.history.nodes[]
        | select(any(.checkSuites.nodes[]; .workflowRun.event == "push" and any(.checkRuns.nodes[].name; . == $job or startswith($job + " "))))
        | .oid) // empty;

def affected($selection):
    $selection as {$targets, $configuration}
    | ["affected", "--targets=\($targets | join(","))", ($configuration | strings | "--configuration=\(.)"), "--explain=\($ENV.RUNNER_TEMP)/affected.json"]
    | @sh;

def tasks($selection; $affected):
    $selection as {$targets, $configuration}
    | INDEX($affected[]; split(":")[:2] | join(":")) as $changed
    | [.nodes[].data | select(.root != "." and qualified($selection))]
    | .[] | .name as $name
    | $targets[] as $target
    | .targets[$target] | values
    | select($configuration == null or .configurations[$configuration] != null)
    | select($changed["\($name):\($target)"])
    | {$name, $target, $configuration, alone: (.parallelism == false)};

def batches:
    group_by(.name, .configuration)
    | map({project: .[0].name, configuration: .[0].configuration, targets: map(.target) | unique, alone: all(.[]; .alone)})
    | group_by(.targets, .configuration)[]
    | .[0] as {$targets, $configuration}
    | {
        title: "\($targets | join(", "))\(($configuration | strings | " (\(.))") // "") · \(length | count("project"))",
        argv: [
            "--targets=\($targets | join(","))", "--projects=\(map(.project) | join(","))", ($configuration | strings | "--configuration=\(.)"),
            (select(all(.[]; .alone)) | "--output-style=stream-without-prefixes")
        ]
    };

# Each line opens with the title its log section prints
def runs($selection; $affected):
    [[tasks($selection; $affected)] | batches]
    | to_entries[] as {key: $n, value: {$title, $argv}}
    | [$title, ($ENV.NX_TRACE | select(length > 0) | "NX_PROFILE=\(.)-\($n).json"), "NX_FORCE_REUSE_CACHED_GRAPH=true", "nx", "run-many", $argv[]]
    | @sh;

def run_title($selection; $affected):
    [tasks($selection; $affected)] | length
    | "title=\({"0": "No affected tasks"}[tostring] // "Run \(count("affected task"))")";

# Lines for GITHUB_OUTPUT, the commands under their titles and the step title that counts their tasks
def affected_outputs($selection; $affected): "runs<<RUNS", runs($selection; $affected), "RUNS", run_title($selection; $affected);

def engines($affected):
    [.nodes[$affected[]].data.metadata.engines[]?] | unique | select(. != []) | "engines=\(tojson)";

def engines_from_files:
    [.[] | (.EngineAssociation, .EngineVersion) | strings | capture("^(?:UE_)?(?<release>[0-9]+\\.[0-9]+)").release]
    | unique | select(. != []) | "engines=\(tojson)";

# McNeel stores each Windows build under the day its third field stamps as yyddd
def rhino_installer:
    . as $build
    | split(".")[2] as $stamp
    | ("20\($stamp[:2])-01-01T00:00:00Z" | fromdate) + (($stamp[2:] | tonumber) - 1) * 86400
    | "https://files.mcneel.com/dujour/exe/\(strftime("%Y%m%d"))/rhino_\($build).exe";

# --- [RECORDS] --------------------------------------------------------------------------

# Output lines of every task that ran, keyed by task hash, from the files jq reads as raw inputs
def outputs: [inputs as $line | {hash: (input_filename | split("/") | last), $line}] | group_by(.hash) | map({key: .[0].hash, value: map(.line)}) | from_entries;

def output_files: [.tasks[] | select(.cacheStatus == "cache-miss") | ".nx/cache/terminalOutputs/\(.hash)"] | unique[];

def task_id: split(":") | {id: join(":"), project: .[0], target: (.[1:] | join(":"))};

def normalized: split("/") | reduce .[] as $part ([]; if $part == ".." then .[:-1] elif $part == "." or $part == "" then . else . + [$part] end) | join("/");

# Tracked symlinks as path and target lines, so a path a runner resolved through one links to the file GitHub shows
def tracked($links):
    $links | split("\n") | map(select(. != "") | split("\t") | {link: .[0], target: ((.[0] | split("/")[:-1] | join("/")) + "/" + .[1] | normalized)});

def resolved($links): . as $file | first(($links[] | .link as $link | select($file | startswith($link + "/")) | .target + ($file | ltrimstr($link))), $file);

# First workspace file a task's output names, from Python frames or path:line pairs outside installed packages
def location($links):
    ($ENV.GITHUB_WORKSPACE + "/") as $root
    | [.[] | unstyled | gsub("file://"; "")
        | capture("File \"(?<python>[^\"]+)\", line (?<at>\\d+)|(?<![\\w./])(?<path>(?:/|[\\w@][\\w.@+-]*/)[\\w.@+/-]*\\.\\w+):(?<line>\\d+)"; "g")
        | {file: ((.python // .path) | ltrimstr($root) | resolved($links)), line: ((.at // .line) | tonumber)}
        | select(.file | test("^/|(^|/)(node_modules|\\.pnpm|\\.cache|site-packages)/") | not)][0];

# First error clause of a task's output, without workflow commands a reporter printed
def message:
    [.[] | unstyled | select(test("^\\s*(::|##\\[)") | not)
        | capture("(?<clause>(?:\\b[A-Z][a-z]+ )*[A-Za-z]*(?:Error|error|ERROR)\\b.*)").clause | stripped | sub("^(?:Error|error|ERROR): "; "")][0]
    | if . != null and length > 120 then "\(.[:119])…" else . end;

# Stack programs prefix each Pulumi line with the stack name, and Pulumi closes each operation with resource counts
def stack_facts:
    map(unstyled | capture("^(?<stack>[^ |]+) \\| (?<text>.*)$")) | group_by(.stack)[]
    | select(any(.[]; .text | test("^(Previewing|Updating|Resources:)")))
    | {
        stack: .[0].stack,
        preview: any(.[]; .text | startswith("Previewing")),
        url: ([.[].text | capture("View (?:Live|in Browser)[^:]*: (?<url>\\S+)").url][0]),
        counts: [.[].text | capture("^\\s+[-+~]?\\s*(?:\\d+ changes?\\. )?(?<n>\\d+) (?<what>to create|to update|to delete|to replace|created|updated|deleted|replaced|unchanged|errored)$") | .n |= tonumber]
    };

# Keeps one command's tasks with the facts its output holds, and the tasks Nx names as never started in its closing report
def record($run; $title; $report; $links):
    outputs as $outputs
    | tracked($links) as $links
    | ($report | split("\n") | map(unstyled)) as $lines
    | ([$lines | to_entries[] | select(.value | startswith("Tasks not run because")) | .key][0]) as $from
    | {
        title: $title,
        startTime: $run.run.startTime,
        endTime: $run.run.endTime,
        tasks: [$run.tasks[] | ($outputs[.hash] // []) as $output | . + {
            failure: (select(.status != 0) | {message: ($output | message), location: ($output | location($links))}),
            stacks: [$output | stack_facts]
        } // . + {stacks: [$output | stack_facts]}],
        skipped: [$from | values | $lines[. + 1:] | .[:(map(test(":$")) | indices(true)[0])][] | capture("^- (?<id>\\S+)$").id]
    };

# A task two commands share counts once by its most severe run, and a task Nx never started counts as skipped
def task_rows($outputs):
    ([.[].tasks[]] | group_by(.taskId) | map(max_by([.status != 0, .cacheStatus == "cache-miss", .endTime]))) as $finished
    | ($finished | map(.taskId)) as $ids
    | ($finished | map((.taskId | task_id) + {
        start: .startTime,
        state: (if .status != 0 then "failed" elif .cacheStatus == "cache-miss" then "passed" else "cached" end),
        elapsed: ((.endTime | seconds) - (.startTime | seconds)),
        failure: (.failure // {}),
        stacks: (.stacks // []),
        output: ($outputs[.hash] // [])
    }))
    + ([.[].skipped[]?] | unique - $ids | map(task_id + {start: null, state: "skipped", elapsed: 0, failure: {}, stacks: [], output: []}));

def tally: . as $rows | parts | map(. as {$state} | . + {count: ($rows | map(select(.state == $state)) | length)});

def ran: map(select(.state == "passed" or .state == "failed"));

def broken: map(select(.state == "failed" or .state == "skipped")) | sort_by(.state != "failed", .start);

def elapsed: map((.endTime | seconds) - (.startTime | seconds)) | add // 0;

def stack_rows: map(. as $task | .stacks[] | . + {project: $task.project, state: $task.state});

def changed: map(select(.what | IN("unchanged", "errored") | not) | .n) | add // 0;

def stacks($infra; $operation): "projects=\(join(","))", "infra=\(any(. == $infra))", "apps=\(. - [$infra] | join(","))", "title=\($operation) \(length | count("stack"))";

# --- [ANNOTATIONS] ----------------------------------------------------------------------

def property: gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A") | gsub(":"; "%3A") | gsub(","; "%2C");

def annotation:
    .failure as {$message, $location}
    | "::error \([($location | values | "file=\(.file | property),line=\(.line)"), "title=\("\(.id) failed" | property)"] | join(","))::\($message // "Task failed with no error line" | gsub("%"; "%25"))";

# --- [BLOCKS] ---------------------------------------------------------------------------

def html_code: "<code>\(@html)</code>";

def outcome: "### \(.)", "";

# Column names come from the first row, and columns named in $right hold numbers
def table($right; rows):
    [rows] | select(. != [])
    | (.[0] | keys_unsorted) as $columns
    | ("| \($columns | join(" | ")) |"),
      ("|\($columns | map(if IN($right[]) then "--:" else ":--" end) | join("|"))|"),
      (.[] | "| \([.[$columns[]] | tostring | gsub("\\|"; "\\|") | gsub("\n"; " ")] | join(" | ")) |"),
      "";

# Each section is one line whose answer stands alone, with its detail one fold away
def fold($label; $answer; $open; body): "<details\({"true": " open"}[$open | tostring] // "")>", "<summary><b>\($label)</b> &nbsp; \($answer)</summary>", "", body, "</details>", "";

def meter: tally | select(map(.count) | add > 0) | "\(math_bar) &nbsp; \(counts)", "";

# --- [SECTIONS] -------------------------------------------------------------------------

# Opens the first failures, and folds the rest so a run with hundreds stays one screen
def failed_section($reports):
    broken | select(. != [])
    | def rows:
        table(["Time"]; .[] | .failure as {$message, $location} | {
            Task: "`\(.id)`",
            Error: ({"skipped": "Not run, a dependency failed"}[.state] // $message // "No error line"),
            Where: (($location | values | source_link) // ""),
            Time: ((.elapsed | select(. > 0) | duration) // "")
        });
    fold("Failed"; map(.id | html_code) | names(3); true;
        (.[:5] | rows),
        (.[5:] | select(. != []) | fold("More"; length | count("task"); false; rows)),
        (.[:5] | map(select(.state == "failed") | "`nx run \(.id)`") | select(. != [] and $ENV.NX_PLAN != null) | "Rerun: \(join(" · "))", ""),
        "[Job log](\(job_url))\(($reports | values | " · [Reports](\(.))") // "")", "");

def stack_section($subjects):
    (stack_rows | sort_by(.state != "failed", .project)) as $stacks
    | ($subjects - map(select(.stacks != []) | .project)) as $missing
    | select($stacks != [] or $missing != [])
    | fold("Stacks";
        "\($stacks | map(.stack | html_code) | names(3))\(($missing | select(. != []) | " · \("\(length) not reached" | math("failed"))") // "")";
        false;
        table([]; ($stacks[] | {
            Stack: "`\(.stack)`",
            Project: "`\(.project)`",
            Result: ({"failed": "Failed"}[.state] // (if .preview then "Previewed" else "Applied" end)),
            Changes: (.counts | map("\(.n) \(.what)") | join(", ") | select(. != "") // "Unreported"),
            Pulumi: ((.url | values | "[Update](\(.))") // "")
        }), ($missing[] | {Stack: "", Project: "`\(.)`", Result: "Not reached", Changes: "", Pulumi: ""})));

def project_section:
    (map(.project) | unique | length) as $all
    | ran | select(. != [])
    | group_by(.project)
    | map({project: .[0].project, targets: (map(.target) | unique), tally: tally, broken: (broken | length), elapsed: (ran | map(.elapsed) | add // 0)})
    | max_by(.elapsed) as $longest
    | sort_by(-.broken, -.elapsed)
    | fold("Projects";
        "\(length) of \($all | count("project")) ran · longest \($longest.project | html_code) \($longest.elapsed | duration)";
        false;
        table(["Task time"]; .[] | {
            Project: "`\(.project)`",
            Targets: (.targets | map("`\(.)`") | names(6)),
            Result: (.tally | counts),
            "Task time": (.elapsed | duration)
        }));

def time_section($run; $reports):
    ran | sort_by(-.elapsed)
    | (map(.elapsed) | add // 0) as $busy
    | select($busy > 0)
    | fold("Time";
        "longest \(.[0].id | html_code) \(.[0].elapsed | duration), \(.[0].elapsed * 100 / $busy | percent) of task time";
        false;
        table(["Time"]; .[:10][] | {Task: "`\(.id)`", Time: (.elapsed | duration), Share: (.elapsed * 100 / $busy | percent)}),
        "\($busy | duration) of task time ran in parallel within \($run | duration)\((length - 10 | select(. > 0) | " · \(count("shorter task")) not shown") // "")\(($reports | values | select($ENV.NX_TRACE // "" | . != "") | " · [Timing traces](\(.))") // "")", "");

def remote_cache:
    ($ENV | select(.NX_DISABLE_REMOTE_CACHE == "true" or .NX_SKIP_NX_CACHE == "true" or (.NX_SELF_HOSTED_REMOTE_CACHE_SERVER // "") == "") | "off")
    // {"true": "read-only"}[$ENV.NX_SELF_HOSTED_REMOTE_CACHE_READ_ONLY // ""] // "read and write";

# Sizes are what each store holds on disk when the job ends, after installs and saves
def cache_rows($sizes):
    ($sizes | split("\n") | map(select(. != "") | split("\t") | {key: (.[1] | split("/") | last), value: (.[0] | tonumber * 1024)}) | from_entries) as $bytes
    | $ENV.STEPS | values | fromjson | to_entries[] | select((.value.outputs."cache-primary-key" // "") != "")
    | {
        Cache: "`\(.key)`",
        State: (.value.outputs | if ."cache-hit" == "true" then "Restored" elif (."cache-matched-key" // "") != "" then "Restored an older key" else "Missed" end),
        "On disk": (($bytes[.key] | values | size) // "Unmeasured")
    };

def cache_section($sizes):
    [cache_rows($sizes)] as $stores
    | map(select(.state == "cached")) as $cached
    | select($stores != [] or $cached != [])
    | fold("Caches";
        [
            ($stores | map(select(.State != "Missed")) | length | select(. > 0) | "\(count("store")) restored"),
            ($stores | map(select(.State == "Missed") | .Cache | ltrimstr("`") | rtrimstr("`") | html_code) | select(. != []) | "\(join(", ")) missed"),
            "remote cache \(remote_cache)"
        ] | join(" · ");
        false;
        table(["On disk"]; $stores[]),
        table(["Tasks"]; $cached | group_by(.target)[] | {Target: "`\(.[0].target)`", Tasks: length, Projects: (map("`\(.project)`") | names(8))}));

def plan:
    $ENV.NX_PLAN | values | fromjson
    | "Targets \(.targets | map("`\(.)`") | join(", "))\((.configuration | strings | " in configuration `\(.)`") // "")"
      + ((.require // {}) | to_entries | map(" of projects whose `\(.key)` include \(.value | map("`\(.)`") | either)") | join(","))
      + ((.reject // {}) | to_entries | map(", except projects whose `\(.key)` include \(.value | map("`\(.)`") | either)") | join(""));

# Nx names each selected task's reasons: a changed input file, a producer it reads, or a moved package
def reason:
    {
        "input-file": "`\(.file)`",
        "dependent-output": "outputs of `\(.producer)`",
        "project-configuration": "configuration in `\(.file)`",
        "deleted-project-configuration": "deleted `\(.file)`",
        "lockfile": "lockfile `\(.file)`",
        "npm-package": "package `\(.package)`",
        "external-dependencies": "external dependencies in `\(.file)`",
        "moved-ecosystem": "every \(.ecosystem) package",
        "custom-hasher": "custom hasher"
    }[.kind] // .kind;

def change_section($commits; $explanation):
    $ENV.NX_BASE | values | select(. != "")
    | ($commits | split("\n") | map(select(. != "") | split("\t") | {sha: .[0], subject: (.[1:] | join("\t"))})) as $list
    | ($explanation.affected // {} | to_entries | map({Task: "`\(.key)`", Reason: (.value | map(reason) | unique | names(3))})) as $why
    | fold("Changes";
        "\($list | length | count("commit")) since \($ENV.NX_BASE[:7] | html_code)\(($why | select(. != []) | " · \(length | count("task")) selected") // "")";
        false;
        ($list[:10][] | "- \(.sha | commit_link) \(.subject)"),
        ($list | length - 10 | select(. > 0) | "- \(.) older commits"),
        "",
        table([]; $why[]),
        "Compared \(comparison_link)\((plan | ". \(.)") // "")", "");

def tool_rows($tools):
    {Tool: "Runner", Version: "\((($ENV.ImageOS | values | "\(.) \($ENV.ImageVersion // "")") // $ENV.RUNNER_ENVIRONMENT)), \($ENV.RUNNER_OS) \($ENV.RUNNER_ARCH)"},
    ($ENV.NIX_GCROOT | values | {Tool: "Nix shell", Version: "`\(split("/") | last | sub("^[a-z0-9]{32}-"; "") | sub("-env$"; ""))`"}),
    ($ENV.XCODE_SDK_BUILD | values | {Tool: "Xcode and SDK", Version: .}),
    ($ENV.ENGINE | values | {Tool: "Unreal Engine", Version: .}),
    ($ENV.RHINO_BUILD | values | {Tool: "Rhino", Version: .}),
    ($tools | to_entries[] | select(.value != "") | {Tool: .key, Version: .value});

def tool_section($tools):
    [tool_rows($tools)]
    | fold("Tools"; .[:3] | map("\(.Tool) \(.Version | gsub("`"; "") | html_code)") | join(" · "); false; table([]; .[]));

# --- [SUMMARIES] ------------------------------------------------------------------------

def stack_outcome($run):
    (map(select(.state == "failed")) | length) as $failed
    | (if .[0].preview then ["previewed", "planned"] else ["applied", "made"] end) as [$done, $changes]
    | [
        ($failed | select(. > 0) | "\(.) failed" | math("failed")),
        "\((select($failed > 0) | "\(length - $failed) of ") // "")\(length | count("stack")) \($done)",
        "\(map(.counts | changed) | add // 0 | count("resource change")) \($changes)",
        ($run | duration)
      ] | join(" · ");

def task_outcome($run):
    (map(select(.state == "failed")) | length) as $failed
    | (map(select(.state == "skipped")) | length) as $skipped
    | [
        ($failed | select(. > 0) | "\(.) failed" | math("failed")),
        ($skipped | select(. > 0) | "\(.) skipped" | math("skipped")),
        (select($failed + $skipped == 0) | "Passed"),
        (length | count("task")),
        ($run | duration)
      ] | join(" · ");

# Job status decides a failure or cancellation no Nx record holds, so a broken setup or a timeout never reads as idle
def job_summary($records; $sizes; $tools; $commits; $explanation; $idle; $subjects):
    ($records | task_rows({})) as $rows
    | ($records | elapsed) as $run
    | ($rows | stack_rows) as $stacks
    | ($ENV.STEPS | values | fromjson | [.[].outputs."artifact-url" | values][0]) as $reports
    | (if ($ENV.JOB_STATUS | IN("failure", "cancelled")) and ($rows | broken) == [] then "\("Job \({"failure": "failed"}[$ENV.JOB_STATUS] // $ENV.JOB_STATUS)" | math("failed")) before any task failed · [Job log](\(job_url))"
       elif $rows == [] then $idle
       elif $stacks != [] then $stacks | stack_outcome($run)
       else $rows | task_outcome($run) end | outcome),
      ($rows | meter),
      ($rows | failed_section($reports)),
      ($rows | stack_section($subjects)),
      ($rows | project_section),
      ($rows | time_section($run; $reports)),
      ($rows | cache_section($sizes)),
      change_section($commits; $explanation),
      tool_section($tools);

# --- [RELEASES] -------------------------------------------------------------------------

# Rows are next versions on a dry run, else the tags of the release commit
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

# Rows are GitHub releases with their assets, as gh release view prints them
def release_summary($attestation):
    [.[].assets[]] as $assets
    | ([(length | count("release")) + " published", ($assets | length | count("asset")), ($assets | select(. != []) | map(.size) | add | size)] | join(" · ") | outcome),
      fold("Assets"; [($assets | map(.name | html_code) | names(3) | select(. != "") // "No assets"), ($attestation | select(. != "") | "<a href=\"\(.)\">digests attested</a>")] | join(" · "); length <= 3;
          table(["Size"]; .[] | .tagName as $tag | (.assets | if . == [] then [{name: null}] else . end)[] | {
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

def credentials: [$ENV.CREDENTIALS | fromjson | .[] | select(($ENV[.] // "") == "")] | select(length > 0) | error("Publishing requires \(join(", "))");

# --- [LOGS] -----------------------------------------------------------------------------

# Logs read in three depths too: a rule over the section title, one line per task, and its output folded
def heading($title): ("─" * 80 | dim_ansi), "\u001b[1m\($title)\u001b[22m";

# Frames inside installed packages say nothing about the workspace, so a failure prints the lines that do
def relevant:
    (map(select(unstyled | test("^\\s*(::|##\\[)|^\\s+at .*(node_modules|\\.pnpm)/|File \".*(site-packages|\\.cache)/") | not))) as $kept
    | $kept[], (length - ($kept | length) | select(. > 0) | "\(count("line")) from installed packages and workflow commands hidden" | dim_ansi);

def command_log:
    outputs as $outputs
    | ([.] | elapsed) as $run
    | [.] | task_rows($outputs)
    | (map(.project | length) | max // 0) as $width
    | (map(.target | length) | max // 0) as $span
    | def line($label; $detail): "\($label | pad(9))\(.project | pad($width))  \(.target | pad($span))  \(((.elapsed | select(. > 0) | duration) // "") | lpad(7))  \($detail)";
    (broken[] | line(.state as $state | $state | pad(9) | ansi($state); (.failure.location | values | place) // ""), (select(.state == "failed") | annotation, (.output | relevant))),
    (ran | map(select(.state == "passed")) | sort_by(-.elapsed)[]
        | line("passed" | pad(9) | ansi("passed"); .stacks | map("\(.stack): \(.counts | map("\(.n) \(.what)") | join(", "))") | join(" · ")) as $title
        | (.output | map(select(test("^\\s*(::|##\\[)") | not))) as $output
        | if $output | any(test("\\S")) then "::group::\($title)", $output[], "::endgroup::" else $title end),
    (map(select(.state == "cached")) | select(. != [])
        | "::group::\("cached" | pad(9))\(length | count("task")) · \(map(.target) | unique | names(4))", (.[] | "\("" | pad(9))\(.project | pad($width))  \(.target)"), "::endgroup::"),
    (tally | "\("total" | pad(9))\((ansi_bar | "\(.)  ") // "")\((ansi_counts | select(. != "") | "\(.) · ") // "")\($run | duration)");

# A command that left no Nx record, such as a credential check, still closes its section with its exit code
def command_failure($title; $status): select($status != 0) | "\("failed" | pad(9) | ansi("failed"))\($title) exited with code \($status)";
