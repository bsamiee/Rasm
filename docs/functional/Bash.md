# [BASH]

Functional Bash 5.3: string records, `REPLY` returns, command-array partial application, exit-status results, scoped effects, and generated functions.

## [01]-[RUNTIME]

Scripts open with one prelude fixing errexit, expansion, and loadable semantics, listing only the `shopt` options and loadables a line exercises:
```bash
set -Eeuo pipefail
shopt -s array_expand_once extglob inherit_errexit lastpipe nullglob varredir_close
enable dsv fltexpr kv ln mktemp rm stat strptime
```
- Under `inherit_errexit`, a failure inside `${ ...;}` or `${|...;}` exits the shell even beneath `!`, `||`, `case`, `local`, or a tested caller
- `$(...)` forks a subshell that inherits errexit only outside a tested context, `$(<f)` reads a file without the fork, and `${ <f;}` reads nothing
- `local x=$(<f)` returns `local`'s 0 over a missing file, while `local x=${|REPLY=$(<f);}` exits on it under `inherit_errexit`
- `extglob` enables `@(...)` patterns, and `array_expand_once` keeps `unset "m[${key}]"`, `printf -v`, and `read` from running a key as code
- `enable` loads each named loadable from `BASH_LOADABLES_PATH`, and loadables replace `cut`, `stat`, `seq`, `bc`, and `date` forks with builtins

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
- Ids decoded to their documented shape (`[[:xdigit:]-]{36}`) by one regex enter SQL, regexes, and paths unescaped, and other ids fail the decode
- Schemas are command arrays holding a partially applied `Rec.read`, `"${Order[@]}" "${line}"` decodes, and a schema read once stays inline
- Every value is one string (a scalar, an `@Q` list, an `@K` record), and `REPLY`, array cells, and arguments nest as `ledger[${o[id]}]=${o[*]@K}`
- `declare -A o="(${r} status held)"` reparses pairs with later keys winning, while `declare -A o=("${kv[@]}")` joins the expansion into one key
- JSON enters as `jq` `@sh` pairs and leaves as `"${o[@]@k}"` words a `jq -n --args` reduce folds, and `kv -A cfg -s ' ='` reads `key = value` files
- Files a writer can leave truncated take a per-file `rg -q` of a decoded value, atomic writes `jq -n inputs`, as `jq` reads operands as one stream
- Paths derive from a tool's naming rule (`${n:0:2}/${n:2:2}/${n}`), a glob under its output root, or the cwd relative paths read until a `cd`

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
- `${|declare -i w=3 h=4; REPLY=$((w * h));}` is a let-expression: its locals end with it and the positional parameters stay shared
- `local -` scopes `set` options and `local IFS` a `${a[*]}` join, and one `local` expands all words before assigning, so dependents need a later one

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
- `${Stock[n > 0]}` indexes by a boolean, `${v:+w}` keeps a word or nothing, `${t[k]:?w}` fails a miss, and `b + (c) * (a - b)` selects a number
- `case` arms printing words make `${ case ...;}` an expression, `;;&` resumes matching at the next arm, and `;&` falls through to its body untested
- `case` returns 0 when no arm matches, so an empty `*) ;;` arm changes nothing and goes, as does any checker rule demanding a default arm
- `a && b || c` runs `c` after `b` fails and is no if-else, and a function ending in `[[ c ]] && b` returns 1 whenever `c` is false

## [05]-[ITERATION]

Expansions over `[@]` map, generated expressions fold, `printf` zips, `compgen` filters, and `mapfile -C` traverses a stream:
```bash
stems=("${paths[@]##*/}")
flags=("${stems[@]/#/--exclude=}")
total=$((${qty[*]/%/+}0))
max=${|fltexpr "REPLY = ${qty[*]/*/fmax(&,} -inf ${qty[*]/*/)}, 1";}
printf -v tsv '%s\t%s\n' "${o[@]@k}"
declare -A seen="(${|printf -v REPLY '[%q]= ' "${ids[@]}";})"
compgen -V docs -X '!*.json' -W "${files[*]@Q}"
mapfile -t -d '' -C Order.sync -c 1 batch < <(find . -name '*.json' -print0)
wait $!
```
- `/#` and `/%` prefix and suffix every element, `&` in a replacement is the match, `@U`, `@u`, and `@L` map case, and `${a[@]:i:n}` slices
- Substitutions render a fold as one expression: `${xs[*]/%/+}0` sums, and `fmax(&,` per element closed by `)` per element nests a right fold
- `printf` reuses its format until arguments run out, a 2-slot format zipping `@k` pairs and `[%q]= ` building a set that drops duplicates
- `compgen -X '!pat' -V` filters into an array without a subshell, `-W` honors `@Q` quoting, and no match returns 1
- Globs under `nullglob` passed to a reader that falls back to stdin or the cwd without paths take a trailing `/dev/null`, in place of a count guard
- No `mv` loadable exists, so a batch rename evaluates `${ printf 'ln -- %q.{a,b}\n' "${paths[@]%.a}";}` and ends in one `rm -- "${paths[@]}"`
- `mapfile -s` drops, `-n` takes, `-d ''` splits on NUL, and `-C f -c 1` calls `f index line` per record, a failing `f` exiting under errexit
- `lastpipe` keeps a `producer | mapfile` array in the shell, `wait $!` reads a `< <(producer)` status, and both give 141 if `mapfile -n` stops early
- Function recursion grows the C stack until the shell segfaults, and `FUNCNEST` turns runaway depth into a fatal error

## [06]-[FAILURE]

Status is the result tag, `Fault` names sysexits codes, adapters map foreign statuses once, and one ERR trap owns defects:
```bash
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s in %s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" \
    "${BASH_SOURCE[0]}" "${LINENO}" "${FUNCNAME[*]-main}" >&2' ERR
trap 'exit $((128 + BASH_TRAPSIG))' INT TERM
declare -Ar Fault=([dataerr]=65 [noinput]=66 [unavailable]=69 [tempfail]=75)
declare -Ar CurlFault=([6]=unavailable [7]=unavailable [22]=noinput [28]=tempfail)
Http.get() { curl -fsS -- "$1" || return "${Fault[${CurlFault[$?]:?unmapped curl status}]}"; }
body=${ Http.get "${url}" || case $? in "${Fault[noinput]}") echo '{}' ;; *) return ;; esac;}
export -f Order.sync
printf '%s\0' "${ids[@]}" | parallel -0 --halt now,fail=1 Order.sync
```
- Errexit is off inside a function that `if`, `&&`, `||`, or `!` tests, and a partial function joins fallible steps with `&&` or `|| return`
- `case $?` arms see the tested status until a command runs, and a bare `return` propagates it, ending `${ ...;}` as it ends a function
- `PIPESTATUS` holds each stage's status in an `||` arm and the ERR trap, which sees the last alone when an external last stage fails under `lastpipe`
- `pipefail` returns the rightmost failing stage, so a producer with a status to keep writes files first (`curl --fail-early -o a <u1> -o b <u2>`)
- `parallel --halt now,fail=1` stops at the first failure, and `--halt never` exits with its failed-job count after every item
- `wait -n -p pid "${!job[@]}"` names whichever job finished, and a `job[$!]=item` map attributes each failure
- Unmapped foreign statuses fail the `:?` expansion, an error fatal even inside a tested function
- Reads of another program's state map a fault to the fallback arm in `${ cmd 2>/dev/null || :;}`, `sqlite3 -readonly` failing on a missing file
- `[[ -v m[${k}] ]]` tests presence, `${m[${k}]-d}` defaults absence, and `${x+set}` separates unset from empty
- `main` alone calls `exit`, and every other function returns a status
- `exit $((128 + BASH_TRAPSIG))` in a signal trap sets the conventional status and still runs the `EXIT` trap

## [07]-[EFFECTS]

Pure functions write `REPLY`, namerefs, and statuses, effects stay in brackets, coprocesses, and `main`, and dependencies are command arrays:
```bash
Tmp.with() (
    dir=${ mktemp -d;} &&
        trap 'rm -rf -- "${dir}"' EXIT &&
        "$@" "${dir}"
)
coproc Jq { jq --unbuffered -c '.qty * 2'; }
printf '%s\n' "${json}" >&"${Jq[1]}"
read -r -u "${Jq[0]}" doubled
declare -a Http=(curl -fsS)
{ printf '%s\n' "${rows[@]}" >&"${log}"; } {log}>>run.log
trap "${ trap -P EXIT;}"$'\n''rm -f -- run.lock' EXIT
```
- `Tmp.with` ends cwd, options, traps, and the directory with its subshell, its `EXIT` trap running after a failing step that `set -E` reports twice
- Scripts end in `exec cmd` only while no `EXIT` trap is pending, which `exec` skips, saving a fork and giving `cmd` the script's parent as `$PPID`
- Flags restating a tool default go (`tar -z` on extraction, `sqlite3 -batch`), and flags overriding user config files stay (`rg -N`, `sqlite3 -list`)
- Callers rebind a dependency for one call tree with `local -a Http=(Fake.http)` or a prefix assignment (`CLOCK=fixed Report.daily`)
- `${|local GLOBSORT=-mtime; local -a l=(*.log); REPLY=${l[0]-};}` names the newest log, and a `-` reverses any `GLOBSORT` key
- `varredir_close` closes a `{log}` descriptor when its command ends, and `trap -P` prints an action that a newline-joined trap extends
- `%(...)T`, `EPOCHREALTIME`, `BASH_MONOSECONDS`, and `SRANDOM` read clocks and randomness without forking

## [08]-[DENSITY]

Function families derive from the table or prefix they share, and decorators rewrite a function through its own source:
```bash
eval "${ printf 'Fault.%s() { printf "%%s: %%s\\n" "${FUNCNAME[0]#*.}" "$*" >&2; return %s; }\n' "${Fault[@]@k}";}"
main() { "Cmd.${1:?${ compgen -A function Cmd.;}}" "${@:2}"; }
Fn.wrap() { local src=${ declare -f "$2";} && eval "$2.raw${src#"$2"}"$'\n'"$2() { $1 $2.raw \"\$@\"; }"; }
Trace.call() { printf '+ %s\n' "${*@Q}" >&2 && "$@"; }
Fn.wrap Trace.call Http.get
```
- `main` dispatches by derived name, and `${1:?...}` prints the `Cmd.` registry only when the subcommand is absent
- `Fn.wrap` renames a function to `.raw` and rebinds its name to a decorator, and recursive calls resolve it at call time through the decorator
- `source -p "${LIB_PATH}" order.bash` loads a namespace module from its own search path and leaves `PATH` alone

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
|  [07]   | `$((c ? a : b))` or `[[ c ]] && x=a \|\| x=b`                  | `${t[c]}` index or `b + (c) * (a - b)`                                  |
|  [08]   | `for` or `while read` mapping, summing, or taking a max        | `[@]` expansions, `$((${xs[*]/%/+}0))`, nested `fmax`, `mapfile -C`     |
|  [09]   | Shell loop grouping keyed lines or JSON fields                 | One `jq` filter (`reduce`, `group_by`, `paths`)                         |
|  [10]   | Hand-rolled job pool of `&`, `wait`, and counters              | `parallel -0 --halt` over NUL-delimited items                           |
|  [11]   | `cleanup` function, temp path passed down as an argument       | `Tmp.with` per command, `mktemp` and `EXIT` trap beside the `main` call |
|  [12]   | Function per table row, `cat <<'EOF'` or `eval` per fixed file | One `printf` template over the table, `printf '%s\n' "<text>" >file`    |
|  [13]   | `$(cmd \|\| true)` or `a && b \|\| true` hiding a defect       | Defect to ERR, fault to `case $?`, `2>/dev/null \|\| :` to a fallback   |
|  [14]   | Nested `if` over pre-initialized empty variables               | Straight-line total steps, `${x:?}` and `${x:-d}` expansions            |
|  [15]   | JSON assembled by a `printf` format                            | `jq -n '$ARGS.named'` with `--arg` and `--argjson`                      |
|  [16]   | `failed=1` mutated inside `while read`                         | `PIPESTATUS`, `parallel` failed count, or `wait $!` on a producer       |
|  [17]   | `find \| while read` forking `grep` per item                   | `[[ -v keep[${p##*/}] ]]` set lookup, one `rm --` over the array        |
|  [18]   | `x=$(f)` returning a scalar, `local x=$(f)` masking its status | `${\|f;}` for a total `f`, `f \|\| case $? in` for a partial one        |
|  [19]   | `((count[k]++))` aborting on the first key                     | `declare -Ai count` and `count[${k}]+=1`                                |
|  [20]   | `$(date +%s)`, `$(basename "$p")`, `ls -t \| head -1`          | `${EPOCHSECONDS}`, `${p##*/}`, a `GLOBSORT=-mtime` glob                 |
|  [21]   | `$(stat -f %z "$f")`, `$(date -j -f %F "$d" +%s)`              | `stat -A st "$f"` then `${st[size]}`, `${ strptime -f %F "$d";}`        |
|  [22]   | `echo "$x" \| bc`, `awk -F,` or `cut -d` per line              | `fltexpr`, `dsv -a f "${line}"`                                         |
|  [23]   | `declare -i n=${in}`, `((x == ${in}))`, `local -n r=${in}`     | `[[ =~ ]]` first: arithmetic and namerefs run `$(...)` in subscripts    |
