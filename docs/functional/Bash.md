# [BASH]

Functional Bash 5.3: string-valued records, `REPLY` returns, command-array closures, status algebra, scoped effects, and metaprograms.

## [01]-[RUNTIME]

One prelude fixes the semantics every later block assumes:
```bash
set -Eeuo pipefail
shopt -s array_expand_once extglob inherit_errexit lastpipe nullglob varredir_close
enable dsv fltexpr kv mktemp stat strptime
```
- `inherit_errexit` arms errexit inside `$(...)`, `${ ...;}`, and `${| ...;}`, and a failure in either brace form exits the shell under `||`
- `array_expand_once` evaluates a subscript once in arithmetic and in assigning builtins, so a key read from input never runs as code
- `lastpipe` keeps `jq ... | mapfile -t xs` results in the shell, and loadables from `BASH_LOADABLES_PATH` (`kv`, `dsv`, `stat`) replace forks

## [02]-[SHAPES]

Schemas are readonly tables from field to refinement, records are `@K` strings held by value, and a namespace owns each operation:
```bash
declare -Ar Fault=([absent]=3 [invalid]=4 [conflict]=5 [unavailable]=6)
declare -Ar Order=([id]='^[A-Z]+[0-9]+$' [qty]='^[1-9][0-9]*$' [status]='^(open|held|closed)$')
declare -Ar Shape_circle=([kind]='^circle$' [r]='^[0-9]+$') Shape_rect=([kind]='^rect$' [w]='^[0-9]+$' [h]='^[0-9]+$')
Rec.new() {
    [[ $1 == [[:alpha:]]*([[:alnum:]_]) ]] && local -n _t=$1 && [[ -n ${_t[*]+1} ]] || return "${Fault[invalid]}"
    shift && local -A _r="(${*@Q})" _bad=() && local _k
    for _k in "${!_t[@]}" "${!_r[@]}"; do [[ -v _t[${_k}] && ${_r[${_k}]-} =~ ${_t[${_k}]} ]] || _bad[${_k}]=; done
    REPLY=${!_bad[*]} && ((${#_bad[@]} == 0)) && REPLY=${_r[*]@K} || return "${Fault[invalid]}"
}
Rec.with() { local -A _r="($2)" && Rec.new "$1" "${_r[@]@k}" "${@:3}"; }
Rec.of_json() {
    local -a _kv && jq --raw-output0 'to_entries[] | .key, "\(.value)"' <<<"$2" | mapfile -td '' _kv || return "${Fault[invalid]}"
    Rec.new "$1" "${_kv[@]}"
}
Shape.new() { Rec.new "Shape_$1" kind "$@"; }
Rec.new Order id A1 qty 3 status open && declare -A ledger=([A1]=${REPLY})
ledger[A1]=${| Rec.with Order "${ledger[A1]}" status held;} && declare -Ar a1="(${ledger[A1]})"
```
- Every value is one string (a scalar, an `@Q` list, an `@K` record), so `REPLY`, array cells, and arguments hold any shape and nest
- `Rec.new` proves the closed field set in one pass, naming every missing, extra, and malformed field in `REPLY` before it fails `invalid`
- `Rec.with` updates by reconstruction with later pairs winning, so every update re-proves every invariant
- `declare -A r="(${v})"` reparses quoted words, while `declare -A r=("${kv[@]}")` joins the whole expansion into one key
- `Shape.new circle r 2` selects a schema by tag, matched as an identifier before `local -n`, as a nameref to `t[$(cmd)]` runs `cmd`

## [03]-[FUNCTIONS]

Each result leaves through one channel (status for the tag, `REPLY` for the value, stdout for streams), and namerefs take data by name:
```bash
Num.op() { local _e="$3 $1 $2" && REPLY=$((_e)); }
Fn.pipe() { REPLY=$1 && shift && local -n _f && for _f; do "${_f[@]}" "${REPLY}" || return; done; }
Fn.def() { eval "$1() { Fn.pipe \"\$1\" ${*:2}; }"; }
succ=(Num.op + 1) half=(Num.op / 2) && Fn.def Price.final succ half && price=${|Price.final 9;}
Text.upper() { local -a MAPFILE=() && (($#)) || mapfile -t && set -- "${@^^}" "${MAPFILE[@]^^}" && REPLY=${*@Q}; }
```
- `${| f;}` reads a total `f` without a fork and exits on its failure, so a partial `f` runs bare as `f || case $? in` and leaves `REPLY`
- Arguments inside `${| ...;}` see its fresh local `REPLY`, so `${| f "${REPLY}";}` passes nothing and the value takes a name first
- Array prefixes partially apply, so value functions take data last and higher-order ones take the callable last as the variadic `"${@:3}"`
- Namerefs as `for` variables bind each named stage array in turn, so `Fn.def` composes a point-free function from stage names
- `Text.upper a b` and `cmd | Text.upper` share one body, and `${v@a}` through a nameref (`A`, `a`, empty) collapses an overload set
- `${| declare -i w=3 h=4; REPLY=$((w * h)); }` is a let-expression: its locals end with it and the positional parameters stay shared
- Past 3 positionals or on a flag parameter, a function takes one record string; `local -` scopes `set` options and `local IFS` scopes joins
- Callers' locals form an implicit reader (`CLOCK=fixed Report.daily`), so combinator locals take `_` to avoid shadowing and circular namerefs

## [04]-[BRANCHING]

Tags name both a variant schema and its arm function, and every other branch is a lookup, an expansion operator, or one `case`:
```bash
Shape.area() { local -A _s="($1)" && "${FUNCNAME[0]}.${_s[kind]}" _s; }
Shape.area.circle() { local -n _c=$1 && fltexpr "REPLY = 3.141592653589793 * _c[r] ** 2"; }
Shape.area.rect() { local -n _c=$1 && REPLY=$((_c[w] * _c[h])); }
compgen -V arms -A function Shape.area. && compgen -V kinds -A arrayvar Shape_ && [[ ${arms[*]#Shape.area.} == "${kinds[*]#Shape_}" ]]
declare -ar Stock=(empty stocked) && label=${Stock[n > 0]} && fee=${Fee[${speed}]:?unknown speed}
args=(${dry:+--dry-run} ${out:+--output "${out}"})
Pred.all() { local _x=$1 && shift && local -n _p && for _p; do "${_p[@]}" "${_x}" || return; done; }
Pred.any() { local _x=$1 && shift && local -n _p && for _p; do "${_p[@]}" "${_x}" && return; done && return 1; }
[[ -f ${path} && ! -L ${path} && ${path##*/} == *.@(json|toml) ]] && Pred.any "${n}" big odd
case ${path##*/} in
    .*) tags+=(hidden) ;;&
    *.@(gz|zst)) tags+=(compressed) ;;&
    *.json?(.@(gz|zst))) tags+=(json) ;;
esac
```
- `Shape.area` dispatches on a tag its schema already refined, and the `compgen` pair asserts at load that every variant has an arm
- `${Stock[n > 0]}` indexes by a boolean, `$((c ? a : b))` selects numbers, `${v:+w}` keeps a word or nothing, `${t[k]:?w}` fails a miss
- Predicates are command arrays (`big=(Num.gt 10)`) that `Pred.all`, `Pred.any`, and `!` combine, and `;;&` resumes matching at the next arm
- `if` stays where a then-arm can fail, as `a && b || c` runs `c` after `b` fails, and as a function's last guard, where `c && b` returns 1

## [05]-[ITERATION]

Expansions over `[@]` map, arithmetic folds, `compgen` filters, `mapfile` drives callbacks, generators unfold, and trampolines recurse:
```bash
stems=("${paths[@]##*/}") && stems=("${stems[@]%.json}") && flags=("${stems[@]/#/--exclude=}")
sum=${qty[*]/%/+}0 && fold=${qty[*]/*/m = & > m ? & : m,}m && total=$((sum)) && max=$((m = qty[0], fold))
printf -v tsv '%s\t%s\n' "${a1[@]@k}" && tagged=("${ids[@]//+([0-9])/<&>}") && window=("${qty[@]:1:2}")
compgen -V docs -X '!*.json' -W "${files[*]@Q}"
Seq.fold() { local -n _xs=$1 && local _x && REPLY=$2 && for _x in "${_xs[@]}"; do "${@:3}" "${REPLY}" "${_x}" || break; done; }
declare -Ai count=() && declare -A groups=()
Row.group() { local -a _f && dsv -a _f -d $'\t' "$2" && count[${_f[1]}]+=1 && groups[${_f[1]}]+="${_f[0]@Q} "; }
mapfile -t -s 1 -C Row.group -c 1 rows <orders.tsv && declare -a held="(${groups[held]})"
Seq.unfold() { local _f=$1 && shift && while "${_f}" "$@"; do local -a _s="(${REPLY})" && printf '%s\0' "${_s[0]}" && set -- "${_s[@]:1}"; done; }
Fib.step() { REPLY="$1 $2 $(($1 + $2))"; }
mapfile -t -d '' -n 10 fib < <(Seq.unfold Fib.step 0 1)
Tramp.run() { local -a next=("$@") && while ((${#next[@]})); do "${next[@]}"; done; }
Gcd.step() { next=() REPLY=$1 && (($2 == 0)) || next=(Gcd.step "$2" $(($1 % $2))); }
Fix.run() { local _p && REPLY=$1 && shift && while _p=${REPLY} && "$@" "${_p}" && [[ ${REPLY} != "${_p}" ]]; do :; done; }
```
- `/#` and `/%` prefix and suffix every element, `&` in a replacement is the match, and `$((name))` evaluates the text of `name`
- `printf` reuses its format until arguments run out, so a 2-slot format zips `@k` pairs; `compgen -X '!pat' -V` filters without a subshell
- `Seq.fold` threads `REPLY` as the accumulator, and a step returning nonzero stops it with the last accumulator kept
- `mapfile -s` drops, `-n` takes and closes the pipe on an endless generator, `-d ''` splits on NUL, and `-C f -c 1` folds per record
- Steps set the caller's `next` by dynamic scope, so `Tramp.run Gcd.step 1071 462` runs in constant stack, and `Fix.run` stops on a repeat

Nested and keyed data folds inside one `jq` process, each family replacing a shell loop:

| [INDEX] | [FAMILY] | [MEMBERS]                                                       | [FITS]                                        |
| :-----: | :------- | :-------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | Entries  | `to_entries` `from_entries` `with_entries` `map_values` `pick`  | Reshaping a record by pairs or paths          |
|  [02]   | Fold     | `reduce` `foreach` `add(f)`                                     | One result, a scan with an extract, a sum     |
|  [03]   | Bound    | `limit` `skip` `first(f)` `isempty` `label` `break`             | Stopping a generator early                    |
|  [04]   | Unfold   | `range/3` `repeat` `recurse(f; cond)` `while` `until`           | Generation and fixed points                   |
|  [05]   | Relate   | `group_by` `unique_by` `INDEX` `IN`                             | Grouping, deduplication, lookup, membership   |
|  [06]   | Paths    | `paths(f)` `getpath` `setpath` `delpaths` `walk` `tostream`     | Recursion over a tree                         |
|  [07]   | Fail     | `try` `catch` `?` `//` `?//` `error(v)` `halt_error`            | Recovery, defaults, destructuring, exit codes |
|  [08]   | Bridge   | `--args` `--jsonargs` `--rawfile` `$ARGS.named` `--raw-output0` | Shell words in, NUL-delimited words out       |

## [06]-[FAILURE]

Status is the result tag, `Fault` codes type expected failures that adapters map from foreign statuses once, and one ERR trap owns defects:
```bash
trap 'Defect.report "$?" "${BASH_COMMAND}" "${BASH_SOURCE[0]}:${LINENO}" "${FUNCNAME[*]}"' ERR && trap 'Sig.on "${BASH_TRAPSIG}"' INT TERM
declare -Ar CurlFault=([6]=unavailable [7]=unavailable [22]=absent [28]=unavailable)
Http.get() { curl -fsS -- "$1" || return "${Fault[${CurlFault[$?]:?unmapped curl status}]}"; }
Order.ensure() { Order.load "$1" || case $? in "${Fault[absent]}") Rec.new Order id "$1" qty 1 status open ;; *) return "$?" ;; esac; }
Order.parse <orders.tsv | Order.store || faults=("${PIPESTATUS[@]}")
export -f Order.sync && printf '%s\0' "${ids[@]}" | parallel -0 --halt now,fail=1 Order.sync
```
- Errexit is off inside any function that `if`, `&&`, `||`, or `!` tests, so fallible steps end in `|| return`, a short-circuit traverse
- `Rec.new`, `Par.each`, and `parallel` without `--halt` (exiting with the failed count) collect every failure like an applicative
- Unmapped foreign statuses fail the `:?` expansion as a defect, and `((...))` or `fltexpr` returns 1 on a zero result
- `[[ -v m[${k}] ]]` tests presence, `${m[${k}]-d}` defaults absence, `${x+set}` separates unset from empty, and `exit` lives in `main`

## [07]-[EFFECTS]

Pure functions write `REPLY`, namerefs, and statuses, effects stay in brackets, jobs, and `main`, and dependencies are command arrays:
```bash
Tmp.with() (dir=${ mktemp -d;} && trap 'rm -rf -- "${dir}"' EXIT && "$@" "${dir}")
Par.each() {
    local -n _xs=$2 && local -A _job=() && local -a _fail=() && local _x
    for _x in "${_xs[@]}"; do Par.reap "$1" && { "${@:3}" "${_x}" & } && _job[$!]=${_x}; done
    Par.reap 1 && REPLY=${_fail[*]@Q} && ((${#_fail[@]} == 0))
}
Par.reap() { local _p && while ((${#_job[@]} >= $1)); do wait -n -p _p "${!_job[@]}" || _fail+=("${_job[${_p}]}") && unset "_job[${_p}]"; done; }
coproc Jq { jq --unbuffered -c '.qty * 2'; }
printf '%s\n' "${json}" >&"${Jq[1]}" && read -r -u "${Jq[0]}" doubled
Http=(curl -fsS) && Order.fetch() { "${Http[@]}" "${API}/orders/$1"; }
Log.latest() { local GLOBSORT=-mtime && local -a _l=(*.log) && REPLY=${_l[0]-}; }
```
- `Tmp.with` is a subshell, so cwd, options, traps, and the directory end with it, and errexit inside still fires `EXIT`
- `Par.each 4 orders Order.sync` bounds parallelism, `wait -n -p` naming each finished job, `Par.reap 1` draining, failures kept per item
- One `jq` coprocess answers N queries for one fork, and `local -a Http=(Fake.http)` rebinds the dependency for one call tree
- `GLOBSORT` sorts globs by `mtime`, `size`, or `numeric`, and `%(...)T`, `EPOCHREALTIME`, `BASH_MONOSECONDS`, `SRANDOM` read without forking

## [08]-[DENSITY]

Repeated declarations derive from one table, and decorators rewrite functions through their own source:
```bash
declare -Ar Level=([debug]=10 [info]=20 [warn]=30 [error]=40)
Log.emit() { (($1 < ${LOG_LEVEL:-20})) || printf '%(%FT%T)T %s\n' -1 "${*:2}" >&2; }
eval "${ printf 'Log.%s() { Log.emit %s "$@"; }\n' "${Level[@]@k}";}"
Fn.wrap() { local _src && _src=${ declare -f "$2";} && eval "$2.raw${_src#"$2"}" && eval "$2() { $1 $2.raw \"\$@\"; }"; }
Memo.call() { declare -gA Memo && local _k=${*@Q} && { [[ -v Memo[${_k}] ]] || { "$@" && Memo[${_k}]=${REPLY}; }; } && REPLY=${Memo[${_k}]}; }
Num.fib() { REPLY=$1 && (($1 < 2)) || REPLY=$((${|Num.fib $(($1 - 1));} + ${|Num.fib $(($1 - 2));})); }
Fn.wrap Memo.call Num.fib
main() { "Cmd.${1:?${ compgen -A function Cmd.;}}" "${@:2}"; }
```
- `Fn.wrap` renames a function to `.raw` and rebinds its name to a decorator, so recursion passes the decorator and `Num.fib 30` runs 31 bodies
- `main` dispatches by derived name, and `${1:?...}` prints the `Cmd.` registry only when the subcommand is absent

## [09]-[SMELLS]

Each smell maps to the construct that removes it:

| [INDEX] | [SMELL]                                                  | [REBUILD]                                                          |
| :-----: | :------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Loop appending `${f##*/}` per item                       | `stems=("${files[@]##*/}")` then `"${stems[@]%.json}"`             |
|  [02]   | Lone `if [[ ${flag} ]]; then args+=(--x); fi`            | `args=(${flag:+--x})`                                              |
|  [03]   | Parallel arrays, or values threaded through 5 signatures | One `@K` record per entity, or caller `local`s read by scope       |
|  [04]   | Global temp path and `trap cleanup EXIT` copied per file | `Tmp.with` subshell bracket                                        |
|  [05]   | Near-identical `cat <<'EOF' >file` emitters              | One `printf` template, one table row per file, one write in `main` |
|  [06]   | `$(cmd \|\| true)`, `a && b \|\| true`                   | Fault status consumed by `case`, or a defect left to ERR           |
|  [07]   | Nested `if` over pre-initialized empty variables         | One `&&` chain of total steps, `${x:?}` and `${x:-d}` expansions   |
|  [08]   | `{ [ a ] && ! [ b ]; } \|\| { ...; }` boolean soup       | One `[[ a && ! b \|\| c ]]`                                        |
|  [09]   | JSON assembled by a `printf` format                      | `jq -n '$ARGS.named'` with `--arg` and `--argjson`                 |
|  [10]   | `failed=1` mutated inside `while read`                   | `PIPESTATUS`, `parallel` failed count, or a fault list in `REPLY`  |
|  [11]   | `find \| while read` forking `grep` per item             | `[[ -v keep[${p##*/}] ]]` set lookup, one `rm --` over the array   |
|  [12]   | `x=$(f)` returning a scalar, `$?` read on the next line  | `${\| f;}` for a total `f`, `f \|\| case $? in` for a partial one  |
|  [13]   | `((count[k]++))` aborting on the first key               | `declare -Ai count` and `count[${k}]+=1`                           |
|  [14]   | `$(date +%s)`, `$(basename "$p")`, `ls -t \| head -1`    | `${EPOCHSECONDS}`, `${p##*/}`, a `GLOBSORT=-mtime` glob            |
|  [15]   | `declare -i n=${input}` or `((x == ${input}))`           | `[[ =~ ]]` refinement first, as arithmetic runs `$(...)` in a key  |
