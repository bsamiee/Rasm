# [BASH]

Functional Bash 5.3: string records, `REPLY` returns, command-array partial application, exit-status results, scoped effects, and generated functions.

## [01]-[RUNTIME]

Scripts open with `set` flags, `shopt` options, and loadables a line exercises (`-u` a name `:?` leaves unchecked), a lone `&&` list with none:
```bash
set -Eeuo pipefail
shopt -s array_expand_once bash_source_fullpath extglob inherit_errexit lastpipe nullglob varredir_close
enable asort dsv fltexpr kv mktemp stat strptime
```
- `${ c;}` runs `c` in the shell like an unnamed function: side effects stay, `exit` ends the shell, `return` ends `c`, and `local` names end with it
- Positional parameters stay shared inside `${ c;}`, and `${|c;}` keeps trailing newlines and leaves stdout untouched where `${ c;}` captures it
- Under `inherit_errexit`, a failure inside `${ ...;}` or `${|...;}` exits the shell even in an argument, `local`, `case`, or a call `!` or `||` tests
- `$(...)` forks a subshell inheriting errexit only when untested, `$(<f)` reads a file or `/dev/stdin` without the fork, and `${ <f;}` reads nothing
- Plain `x=$(<f)` and `x=${ cmd;}` keep a failed status without `inherit_errexit`, and `${|REPLY=$(<f);}` exits where `local` or an argument drops it
- `array_expand_once` keeps arithmetic and builtins that assign or dereference (`printf -v`, `read`, `wait -p`, `test -v`) from running a key as code
- `bash_source_fullpath` stores absolute paths in `BASH_SOURCE`, so `${BASH_SOURCE[0]%/*}` names a script's folder after any `cd`
- Loadables run in the shell without a fork, and `enable` finds them in `BASH_LOADABLES_PATH`, failing on hosts without them
- `type -P <cmd>` resolves the file a command runs without running it, and `-a` lists each hashed and `PATH` match

## [02]-[SHAPES]

Declared shapes hold an invariant a decoder enforces, a tag consumers match, or operations, and every other shape is deleted, inferred, or derived:
```bash
Rec.read() {
    local -a f=("${@:2:$#-2}")
    [[ ${*: -1} =~ $1 ]] && printf -v REPLY "${f[*]/*/& %q}" "${BASH_REMATCH[@]:1}"
}
declare -ar Order=(Rec.read $'^([A-Z]+[0-9]+)\t([1-9][0-9]*)\t(open|held|closed)$' id qty status)
declare -A o="(${|"${Order[@]}" $'A1\t3\topen';} status held)"
declare -A j="(${ jq -r '[to_entries[] | .key, "\(.value)"] | @sh' <<<"${json}";})"
```
- One regex is the schema: its groups refine and split a line in one match, and `${f[*]/*/& %q}` zips producer field names with `BASH_REMATCH`
- `[[ s =~ re ]]` returns 2 and prints the compile error for an invalid `re`, so a schema typo fails as a defect and never reads as no match
- Ids decoded to their documented shape enter SQL, regexes, and paths unescaped, `^(.*)/runs/([[:xdigit:]-]{36})/` taking root and id from one path
- Names read once go inline: a schema, a constant its flag names (`--revision <sha>`), or a function (`main` too) without arguments or a tested status
- Every value is one string (a scalar, an `@Q` list, an `@K` record), and `REPLY`, array cells, and arguments nest as `ledger[${o[id]}]=${o[*]@K}`
- `printf %q` quotes a word for reparsing, `%#q` always single-quotes it, and `%Q` cuts to a precision before quoting (`%.8Q` on an id)
- `declare -A o="(${r} status held)"` reparses pairs with later keys winning, while `declare -A o=("${kv[@]}")` joins the expansion into one key
- JSON enters as `jq` `@sh` pairs and leaves as `"${o[@]@k}"` words a `jq -n --args` reduce folds, and JSON that ends as JSON stays in one filter
- Files a writer can leave truncated take `rg -q "\"${id}\""` on a quoted value, atomic writes `jq -n inputs`, as `jq` reads operands as one stream
- Paths and ids derive from a tool's naming rule (`${n:0:2}/${n:2:2}/${n}`, `${id}.${f##*/}`), a glob under its output root, or the cwd until a `cd`

## [03]-[FUNCTIONS]

Each result leaves through one channel (status for a tag, `REPLY` for a value, stdout for streams), and namerefs take data by name:
```bash
Num.op() { REPLY=$(("$3 $1 $2")); }
Fn.def() { eval "$1() { REPLY=\$1 && ${|printf -v REPLY '%s "${REPLY}" && ' "${@:2}";}:; }"; }
Fn.def Price.final 'Num.op + 1' 'Num.op / 2'
price=${|Price.final 9;}
```
- `${|f;}` reads a total `f` without a fork and exits on its failure, and a partial `f` runs bare as `f || case $? in` and leaves `REPLY`
- Arguments inside `${|...;}` see its fresh unset `REPLY`, so `${|f "${REPLY}";}` fails under `nounset` until the value takes another name
- Value functions take data last and combinators take a command last as `"$@"`, and leading words in a command array or code string partially apply
- `Fn.def` compiles a point-free pipeline once, format reuse writing one call per stage, and a `*` operand inside a stage takes quotes
- `${1:?usage}` fails a call missing a required argument, `${2-d}` defaults an optional one, and past 3 positionals a function takes one `@K` record
- `${ref@a}` through a nameref reads `A`, `a`, or nothing, and one table keyed by it lets one function serve maps, arrays, and scalars
- Combinator locals take `_`, as callers' locals are visible by dynamic scope and a nameref to a same-named local is circular
- `${|local p=${path%/}; REPLY=${p%/*}:${p##*/};}` is a let-expression for a name read twice, its locals ending with it, positional parameters shared
- `local -` scopes `set` options and `local IFS` a `${a[*]}` join, and one `local` expands all words before assigning, so dependents need a later one
- `local -I x` binds a local copy of the caller's `x` with its attributes, and the caller's `x` keeps its value

## [04]-[BRANCHING]

Tags key a table of arm expressions, and every other branch is an index, an expansion operator, or one `case`:
```bash
declare -Ar Area=([ellipse]='pi * s[w] * s[h] / 4' [rect]='s[w] * s[h]' [tri]='s[w] * s[h] / 2')
Shape.area() { local -A s="($1)" && fltexpr "REPLY = ${Area[${s[kind]}]}, 1"; }
Rec.read "^(${|local IFS='|' && REPLY=${!Area[*]};})"$'\t([1-9][0-9]*)\t([1-9][0-9]*)$' kind w h "${line}"
Shape.area "${REPLY}"
declare -ar Stock=(empty stocked)
label=${Stock[n > 0]}
args=(${dry:+--dry-run} ${out:+--output "${out}"})
tags=(${ case ${path##*/} in
    .*) echo hidden ;;&
    *.@(gz|zst)) echo compressed ;;&
    *.json?(.@(gz|zst))) echo json ;;
    esac;})
```
- `fltexpr` reads a missing `s[k]` as 0 under `nounset` and fails on a zero result, and `Shape.area` appends `, 1` after decoding proves each field
- `fltexpr` reads a scalar `e`, `pi`, `inf`, or `nan` as a constant before any variable and can parse a name starting `ga` as `gamma`
- `${Stock[n > 0]}` indexes by a boolean, `${v:+w}` keeps a word or nothing, `${t[k]:?w}` fails a miss, and `b + (c) * (a - b)` replaces `?:`
- `case` arms printing words make `${ case ...;}` an expression, `;;&` resumes matching at the next arm, and `;&` falls through to its body untested
- `case` returns 0 when no arm matches, so an empty `*) ;;` arm changes nothing and goes, as does any checker rule demanding a default arm
- `a && b || c` runs `c` after `a` or `b` fails, and a function ending in `[[ c ]] && b` returns 1 whenever `c` is false

## [05]-[ITERATION]

Expansions over `[@]` map, generated expressions fold, `printf` zips, `compgen` filters, `asort` orders, and `mapfile -C` traverses a stream:
```bash
stems=("${paths[@]##*/}")
flags=("${stems[@]/#/--exclude=}")
total=$((${qty[*]/%/+}0))
max=${|fltexpr "REPLY = ${qty[*]/*/fmax(&,} -inf ${qty[*]/*/)}, 1";}
printf -v tsv '%s\t%s\n' "${o[@]@k}"
declare -A seen="(${|printf -v REPLY '[%q]= ' "${ids[@]}";})"
compgen -V docs -X '!*.json' -W "${files[*]@Q}"
asort -i -n -r ranked count
mapfile -t -d '' -C Order.sync -c 1 batch < <(find . -name '*.json' -print0)
wait $!
```
- `/#` and `/%` prefix and suffix every element, `&` in a replacement is the match and `\&` a literal one, and `@U`, `@u`, and `@L` map case
- `${a[@]:i:n}` slices, and `${a[@]: -n}` takes the last `n` elements, the space keeping `:-` from reading as a default
- Substitutions render a fold as one expression: `${xs[*]/%/+}0` sums, and `fmax(&,` per element closed by `)` per element nests a right fold
- `printf` reuses its format until arguments run out, a 2-slot format zipping `@k` pairs and `[%q]= ` building a set that drops duplicates
- `compgen -X '!pat' -V` filters into an array without a subshell, `-W` honors `@Q` quoting, and no match returns 1
- `asort -n xs` sorts an indexed array in place, and `asort -i -n -r ranked count` writes map keys to `ranked` by descending value
- Globs with a valid empty result take `nullglob`, required matches `failglob`, and readers falling back to stdin neither, failing on a literal path
- `GLOBSORT` orders glob results by `name`, `numeric`, `size`, `blocks`, `mtime`, `atime`, or `ctime`, a leading `-` descending, and `nosort` unsorted
- Batch renames evaluate `${|printf -v REPLY 'mv -- %q\n' *.a && REPLY=${REPLY//.a/'.{a,b}'};}` where paths hold one `.a`, braces writing both names
- `mapfile -s` drops, `-n` takes, `-d ''` splits on NUL, and `-C f -c 1` calls `f index line` per record, a failing `f` exiting under errexit
- `lastpipe` keeps a `producer | mapfile` array in the shell, `wait $!` reads a `< <(producer)` status, and both give 141 if `mapfile -n` stops early
- A live wait can use `until` with `sleep`, `wait` or a timed `read`. A framed stream can stop at its terminator or read a fixed byte count without consuming the payload after it
- Function recursion grows the C stack until the shell segfaults, and `FUNCNEST` turns runaway depth into a fatal error

## [06]-[FAILURE]

Status is the result tag, `Fault` names sysexits codes, adapters map foreign statuses once, and one ERR trap owns defects:
```bash
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s in %s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" \
    "${BASH_SOURCE[0]}" "${LINENO}" "${FUNCNAME[*]-main}" >&2' ERR
trap 'exit $((128 + BASH_TRAPSIG))' HUP INT TERM
declare -Ar Fault=([usage]=64 [dataerr]=65 [noinput]=66 [unavailable]=69 [tempfail]=75)
declare -Ar CurlFault=([6]=unavailable [7]=unavailable [28]=tempfail)
Http.get() { curl -fsS -- "$1" || return "${Fault[${CurlFault[$?]:?unmapped curl status}]}"; }
body=${ Http.get "${url}" || case $? in "${Fault[unavailable]}") Http.get "${mirror}" ;; *) return ;; esac;}
export -f Order.sync
printf '%s\0' "${ids[@]}" | parallel -0 --halt now,fail=1 Order.sync
```
- ERR traps go in scripts with a step that fails silently (a test, `rg -q`), taking `-E` and `FUNCNAME` for functions and `PIPESTATUS` for pipelines
- Errexit is off inside a function that `&&`, `||`, or `!` tests, and a partial function joins fallible steps with `&&` or `|| return`
- `case $?` arms see the tested status until a command runs, and a bare `return` propagates it, ending `${ ...;}` as it ends a function
- `PIPESTATUS` holds each stage's status in an `||` arm and the ERR trap, which sees the last alone when an external last stage fails under `lastpipe`
- `pipefail` returns the rightmost failing stage, so a producer with a status to keep writes files first (`curl --fail-early -o a <u1> -o b <u2>`)
- `parallel --halt now,fail=1` stops at the first failure, and `--halt never` exits with its failed-job count after every item
- `wait -n -p pid "${!job[@]}"` names whichever job or process substitution finished, and a `job[$!]=item` map attributes each failure
- Unmapped foreign statuses fail the `:?` expansion, an error fatal even inside a tested function
- `curl --fail` folds every HTTP status from 400 up into one exit code, so it stays unmapped and a branch on the status reads `-w '%{response_code}'`
- Another program's database opens as `sqlite3 -ifexists <db> '.timeout <ms>'`, as `-readonly` refuses some WAL files and a lock reads as no row
- `[[ -v m[${k}] ]]` tests presence, `${m[${k}]-d}` defaults absence, and `${x+set}` separates unset from empty
- Script bodies and signal traps alone call `exit`, and `BASH_TRAPSIG` lets one trap serve every signal it lists with the conventional `128 + n`
- `exit` with no status at a trap's top level keeps the status from before the trap, and the `EXIT` trap still runs after a signal trap's `exit`

## [07]-[EFFECTS]

Functions return through `REPLY`, namerefs, and statuses, brackets and coprocesses scope effects, and dependencies are command arrays:
```bash
Tmp.with() (
    dir=${ mktemp -d;} &&
        trap 'rm -rf -- "${dir}"' EXIT &&
        cd "${dir}" && "$@"
)
coproc Jq { jq --unbuffered -c '.qty * 2'; }
printf '%s\n' "${json}" >&"${Jq[1]}"
read -r -u "${Jq[0]}" doubled
declare -a Http=(curl -fsS)
{ printf '%s\n' "${rows[@]}" >&"${log}"; } {log}>>run.log
trap "${ trap -P EXIT;}"$'\n''rm -f -- run.lock' EXIT
```
- `Tmp.with` ends cwd, options, traps, and the directory with its subshell, its `EXIT` trap running after a failing step that `set -E` reports twice
- `${ mktemp -d;}` creates a directory under `TMPDIR` and captures its path without a fork, as the loadable shadows the external `mktemp`
- Named coprocesses run side by side, each exposing `Name[0]`, `Name[1]`, and `Name_PID`, and `wait "${Jq_PID}"` reads its status
- Scripts end in `exec cmd` only while no `EXIT` trap is pending, which `exec` skips, saving a fork and giving `cmd` the script's parent as `$PPID`
- Flags and goals a tool derives or a later flag overrides go (`shasum -a` under `-c`), and one switch skips user config (`rg --no-config`)
- Paths sharing a folder go relative after one `cd` (`env -C` for one command), as absolute ones can enter output, `${OLDPWD}` naming the start folder
- Callers rebind a dependency per call tree with `local -a Http=(Fake.http)`, extend it with `local -a Http=("${Http[@]}" -v)`, or a prefix assignment
- `${|local GLOBSORT=-mtime; local -a l=(*.log); REPLY=${l[0]-};}` names the newest log, and `GLOBIGNORE="d/${id}/*"` drops a tree
- `varredir_close` closes a `{log}` descriptor when its command ends, and `trap -P` prints an action that a newline-joined trap extends
- `read -E -r -p "${prompt}" answer` reads a terminal line through readline with bash completion, `-e` completing file names alone
- `%(...)T` and `EPOCHREALTIME` stamp time, `BASH_MONOSECONDS` differences time a step, and `SRANDOM` draws randomness, each without a fork
- `TIMEFORMAT='%6R'` makes `time` print elapsed seconds to microseconds, and `%U` and `%S` take the same precision digit

## [08]-[DENSITY]

Function families derive from the table or prefix they share, and decorators rewrite a function through its own source:
```bash
eval "${ printf 'Fault.%s() { printf "%%s: %%s\\n" "${FUNCNAME[0]#*.}" "$*" >&2; return %s; }\n' "${Fault[@]@k}";}"
Fn.wrap() { local src=${ declare -f "$2";} && eval "$2.raw${src#"$2"}"$'\n'"$2() { $1 $2.raw \"\$@\"; }"; }
Trace.call() { printf '+ %s\n' "${*@Q}" >&2 && "$@"; }
Fn.wrap Trace.call Http.get
source -p "${BASH_SOURCE[0]%/*}/lib" order.bash
declare -F "Cmd.${1-}" >/dev/null || Fault.usage "${ compgen -A function Cmd.;}" || exit
"Cmd.$1" "${@:2}"
```
- Script bodies dispatch by derived name, and an absent or unknown subcommand exits 64 with the `Cmd.` names on stderr
- `Fn.wrap` renames a function to `.raw` and rebinds its name to a decorator, and recursive calls resolve it at call time through the decorator
- `source -p <dirs> <file>` loads a namespace module from a colon-separated search path, never the cwd, and leaves `PATH` alone

## [09]-[SMELLS]

Each smell maps to the construct that removes it:

| [INDEX] | [SMELL]                                                        | [REBUILD]                                                               |
| :-----: | :------------------------------------------------------------- | :---------------------------------------------------------------------- |
|  [01]   | Schema, constructor, and arm function per variant of one shape | One record spanning variants, one table of arm expressions by tag       |
|  [02]   | Constructor, validator, and JSON reader per record type        | One `Rec.read` over a regex schema, `jq` `@sh` at the boundary          |
|  [03]   | Tag union hand-listed in a regex or `case` beside its table    | Alternation joined from `${!t[*]}` under a scoped `IFS`                 |
|  [04]   | Parallel arrays, option bags, values threaded through calls    | One `@K` record, `"$@"`, or caller `local`s read by scope               |
|  [05]   | `if`/`elif` over a tag, or `for` over stages on every call     | `${t[${tag}]}` arm, `"Cmd.${tag}"` dispatch, or `Fn.def` compiled once  |
|  [06]   | Lone `if [[ ${flag} ]]; then args+=(--x); fi`                  | `args=(${flag:+--x})`                                                   |
|  [07]   | `for` or `while read` mapping, summing, or taking a max        | `[@]` expansions, `$((${xs[*]/%/+}0))`, nested `fmax`, `mapfile -C`     |
|  [08]   | Shell loop counting or grouping keyed lines or JSON fields     | One `jq` filter (`reduce`, `group_by`, `paths`), `sort \| uniq -c`      |
|  [09]   | Job pool of `&`, `wait`, and counters, or a `failed=1` flag    | `parallel -0 --halt`, `PIPESTATUS`, or `wait -n -p` on producers        |
|  [10]   | `cleanup` function, temp path passed down or opening each path | `Tmp.with` per command, or `${ mktemp -d;}`, `EXIT` trap, and one `cd`  |
|  [11]   | Function per table row, `cat <<'EOF'` or `eval` per fixed file | One `printf` template over the table, `printf '%s\n' "<text>" >file`    |
|  [12]   | `$(cmd \|\| true)` or `a && b \|\| true` hiding a defect       | Defect to ERR, expected fault to its `case $?` arm                      |
|  [13]   | Nested `if` over pre-initialized empty variables               | Straight-line total steps, `${x:?}` and `${x:-d}` expansions            |
|  [14]   | JSON assembled by `printf`, its fields split in shell          | `jq -n '$ARGS.named'`, one filter with `{$Id}` and `capture` groups     |
|  [15]   | Written file edited in place, one command per key under `if`   | `jq '(.a, (select($ENV.M == "x") \| .b)) = 1'` before one write         |
|  [16]   | Loop forking `grep`, `cat >>`, or `rm` per file                | `keep[${p##*/}]` lookup, `awk '{ print >>(d "/" FILENAME) }'`, one `rm` |
|  [17]   | `x=$(f)` returning a scalar, `local x=$(f)` masking its status | `${\|f;}` for a total `f`, `f \|\| case $? in` for a partial one        |
|  [18]   | `$(date +%s)`, `$(basename "$p")`, `ls -t \| head -1`          | `${EPOCHSECONDS}`, `${p##*/}`, a `GLOBSORT=-mtime` glob                 |
|  [19]   | `$(stat -f %z "$f")`, `$(date -j -f %F "$d" +%s)`, `$(mktemp)` | `stat -A st "$f"`, `${ strptime -f %F "$d";}`, `${ mktemp;}`            |
|  [20]   | `echo "$x" \| bc`, `cut -d` per line, `IFS='=' read` loop      | `fltexpr`, `dsv -a f "${line}"`, `kv -A cfg -s ' ='`                    |
|  [21]   | `printf '%s\n' "${xs[@]}" \| sort -n` read back into an array  | `asort -n xs`, `asort -i` for map keys by value                         |
|  [22]   | `declare -i n=${in}`, `((x == ${in}))`, `local -n r=${in}`     | `[[ =~ ]]` first: arithmetic and namerefs run `$(...)` in subscripts    |
