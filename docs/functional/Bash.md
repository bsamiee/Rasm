# [BASH]

Functional Bash 5.3: string-valued records, `REPLY` returns, command-array closures, status algebra, scoped effects, and metaprograms.

## [01]-[RUNTIME]

One prelude fixes the semantics every later block assumes:
```bash
set -Eeuo pipefail
shopt -s array_expand_once extglob inherit_errexit lastpipe nullglob varredir_close
enable dsv fltexpr kv mktemp seq stat strptime
```
- `inherit_errexit` arms errexit inside `$(...)`, `${ ...;}`, and `${| ...;}`
- Failures inside either brace form exit the shell even under `||`, `local`, or `declare`, so neither masks a status
- `array_expand_once` expands a subscript once in `unset`, `printf -v`, and `read`, so `unset "m[${key}]"` never runs an input key as code
- `lastpipe` keeps `jq ... | mapfile -t xs` results in the shell, and loadables from `BASH_LOADABLES_PATH` replace `cut`, `stat`, and `date` forks

## [02]-[SHAPES]

Declarations exist only to hold an invariant a decoder checks, a tag a dispatch reads, or an operation, and records are strings held by value:
```bash
declare -ar Order=($'^([A-Z]+[0-9]+)\t([1-9][0-9]*)\t(open|held|closed)$' id qty status)
Rec.read() { local -n _s=$1 && local -a _f=("${_s[@]:1}") && [[ $2 =~ ${_s[0]} ]] && printf -v REPLY "${_f[*]/*/[&]=%q}" "${BASH_REMATCH[@]:1}"; }
Rec.read Order $'A1\t3\topen' && declare -A o="(${REPLY})" && o[status]=held && declare -A ledger=([${o[id]}]=${o[*]@K})
declare -A j="(${ jq -r '[to_entries[] | .key, "\(.value)"] | @sh' <<<"${json}";})" && kv -A cfg -s ' =' <app.conf
```
- One regex is the schema: its groups refine and split a line in one match, and the names after it are the field list
- `${_f[*]/*/[&]=%q}` maps each name into a `printf` slot, so one format zips names with `BASH_REMATCH` and one `Rec.read` serves every type
- Every value is one string (a scalar, an `@Q` list, a `[k]=v` record), so `REPLY`, array cells, and arguments hold any shape and nest
- `declare -A o="(${v})"` reparses quoted words, while `declare -A o=("${kv[@]}")` joins the whole expansion into one key
- Updates assign a restored copy and reserialize with `@K`, and a value read from input passes `Rec.read` before it joins a record
- JSON enters as `jq` `@sh` pairs and leaves as `"${o[@]@k}"` words that `jq -n --args` folds into an object, and `kv -A` reads `key = value` files

## [03]-[FUNCTIONS]

Each result leaves through one channel (status for the tag, `REPLY` for the value, stdout for streams), and namerefs take data by name:
```bash
Num.op() { local _e="$3 $1 $2" && REPLY=$((_e)); }
Fn.def() { local _b && printf -v _b '"${%s[@]}" "${REPLY}" && ' "${@:2}" && eval "$1() { REPLY=\$1 && ${_b% && }; }"; }
succ=(Num.op + 1) half=(Num.op / 2) && Fn.def Price.final succ half && price=${| Price.final 9;}
Text.upper() { local -a MAPFILE=() && (($#)) || mapfile -t && set -- "${@^^}" "${MAPFILE[@]^^}" && REPLY=${*@Q}; }
```
- `${| f;}` reads a total `f` without a fork and exits on its failure, so a partial `f` runs bare as `f || case $? in` and leaves `REPLY`
- Arguments inside `${| ...;}` see its fresh local `REPLY`, so `${| f "${REPLY}";}` passes nothing and the value takes a name first
- Array prefixes partially apply, so value functions take data last and higher-order ones take callables last as the variadic `"${@:2}"`
- `Fn.def` compiles a point-free pipeline once, format reuse writing one call per stage name, so composition runs no loop per call
- Stage names resolve at call time, so a caller's `local -a half=(Num.op '*' 10)` or prefix `CLOCK=fixed Report.daily` rebinds one call tree
- Combinator locals take `_`, as callers' locals are visible by dynamic scope and a nameref to a same-named local is circular
- `Text.upper a b` and `cmd | Text.upper` share one body, and `${v@a}` through a nameref (`A`, `a`, empty) collapses an overload set
- `${| declare -i w=3 h=4; REPLY=$((w * h)); }` is a let-expression: its locals end with it and the positional parameters stay shared
- Past 3 positionals or on a flag parameter, a function takes one record string; `local -` scopes `set` options and `local IFS` scopes joins

## [04]-[BRANCHING]

Tags key a table of arm expressions, and every other branch is an index, an expansion operator, or one `case`:
```bash
declare -Ar Area=([circle]='pi * s[r] ** 2' [rect]='s[w] * s[h]' [tri]='s[b] * s[h] / 2')
Shape.area() { local -A s="($1)" && fltexpr "REPLY = ${Area[${s[kind]}]:?unknown shape}, 1"; }
declare -ar Stock=(empty stocked) && label=${Stock[n > 0]} && args=(${dry:+--dry-run} ${out:+--output "${out}"})
case ${path##*/} in
    .*) tags+=(hidden) ;;&
    *.@(gz|zst)) tags+=(compressed) ;;&
    *.json?(.@(gz|zst))) tags+=(json) ;;
esac
```
- One table of `fltexpr` expressions replaces a schema and an arm function per variant, and `:?` fails a tag with no arm
- `fltexpr` reads an unset field as 0 under `nounset` and returns 1 on a zero result, so `Shape.area` appends `, 1` and fields decode before dispatch
- `${Stock[n > 0]}` indexes by a boolean, `${v:+w}` keeps a word or nothing, `${t[k]:?w}` fails a miss, and `b + (c) * (a - b)` selects a number
- `;;&` resumes matching at the next arm, and `;&` runs the next arm's body without testing it
- `if` stays where a then-arm can fail, as `a && b || c` runs `c` after `b` fails, and as a function's last guard, where `c && b` returns 1

## [05]-[ITERATION]

Expansions over `[@]` map, generated arithmetic folds and unfolds, `compgen` filters, `mapfile -C` drives callbacks, and a trampoline recurses:
```bash
stems=("${paths[@]##*/}") && stems=("${stems[@]%.json}") && flags=("${stems[@]/#/--exclude=}")
sum=${qty[*]/%/+}0 && fold=${qty[*]/*/m += (& > m) * (& - m),}m && total=$((sum)) && max=$((m = qty[0], fold))
printf -v tsv '%s\t%s\n' "${o[@]@k}" && tagged=("${ids[@]//+([0-9])/<&>}") && window=("${qty[@]:1:2}")
compgen -V docs -X '!*.json' -W "${files[*]@Q}"
declare -ai fib=(0 1) && idx=(${ seq -s ' ' 0 $((n - 3));}) && unfold=${idx[*]/*/fib[&+2] = fib[&] + fib[&+1],}1 && ((unfold))
Row.group() { local -a _f && dsv -a _f -d $'\t' "$2" && count[${_f[1]}]+=1 && groups[${_f[1]}]+="${_f[0]@Q} "; }
declare -Ai count=() && declare -A groups=() && mapfile -t -s 1 -C Row.group -c 1 rows <orders.tsv && declare -a held="(${groups[held]})"
Tramp.run() { local -a next=("$@") && while ((${#next[@]})); do "${next[@]}"; done; }
Gcd.step() { next=() REPLY=$1 && (($2 == 0)) || next=(Gcd.step "$2" $(($1 % $2))); }
```
- `/#` and `/%` prefix and suffix every element, `&` in a replacement is the match, and `@u`, `@U`, and `@L` map case
- `$((name))` evaluates the text of `name`, so a substitution writing one expression per element folds (`max`) or unfolds (`fib`) in one evaluation
- `printf` reuses its format until arguments run out, so a 2-slot format zips `@k` pairs; `compgen -X '!pat' -V` filters without a subshell
- `${ seq ...;}` runs the `seq` loadable in the shell, so a computed range costs no fork
- `mapfile -s` drops, `-n` takes and closes the pipe on an endless producer, `-d ''` splits on NUL, and `-C f -c 1` folds per record
- Unbounded tail recursion is the one loop that stays: steps set the caller's `next` by dynamic scope, so `Tramp.run` runs in constant stack
- Fixed-point steps leave `next` empty once their value repeats

## [06]-[FAILURE]

Status is the result tag, `Fault` names sysexits codes, adapters map foreign statuses once, and one ERR trap owns defects:
```bash
trap 'printf "defect: %s exited %s at %s:%s in %s\n" "${BASH_COMMAND}" "$?" "${BASH_SOURCE[0]}" "${LINENO}" "${FUNCNAME[*]-main}" >&2' ERR
trap 'exit $((128 + BASH_TRAPSIG))' INT TERM
declare -Ar Fault=([dataerr]=65 [noinput]=66 [unavailable]=69 [tempfail]=75)
declare -Ar CurlFault=([6]=unavailable [7]=unavailable [22]=noinput [28]=tempfail)
Http.get() { curl -fsS -- "$1" || return "${Fault[${CurlFault[$?]:?unmapped curl status}]}"; }
Http.get "${url}" || case $? in "${Fault[noinput]}") REPLY='{}' ;; *) return ;; esac
curl -fsS -- "${url}" | jq -e '.orders' || faults=("${PIPESTATUS[@]}")
export -f Order.sync && printf '%s\0' "${ids[@]}" | parallel -0 --halt now,fail=1 Order.sync
```
- Errexit is off inside any function that `if`, `&&`, `||`, or `!` tests, so fallible steps end in `|| return`, a short-circuit traverse
- `case $?` arms see the tested status until a command runs, so a bare `return` propagates it, and `PIPESTATUS` after `||` holds every stage
- `parallel --halt now,fail=1` stops at the first failure, and `--halt never` runs every item and exits with the failed count
- `wait -n -p pid "${!job[@]}"` names whichever job finished, so a `job[$!]=item` map attributes each failure
- Unmapped foreign statuses fail the `:?` expansion as a defect
- `exit $((128 + BASH_TRAPSIG))` converts a signal into the conventional status and still runs the `EXIT` trap
- `[[ -v m[${k}] ]]` tests presence, `${m[${k}]-d}` defaults absence, `${x+set}` separates unset from empty, and `exit` lives in `main`

## [07]-[EFFECTS]

Pure functions write `REPLY`, namerefs, and statuses, effects stay in brackets, coprocesses, and `main`, and dependencies are command arrays:
```bash
Tmp.with() (dir=${ mktemp -d;} && trap 'rm -rf -- "${dir}"' EXIT && "$@" "${dir}")
coproc Jq { jq --unbuffered -c '.qty * 2'; }
printf '%s\n' "${json}" >&"${Jq[1]}" && read -r -u "${Jq[0]}" doubled
declare -a Http=(curl -fsS) && "${Http[@]}" "${API}/orders/A1"
latest=${| local GLOBSORT=-mtime && local -a l=(*.log) && REPLY=${l[0]-}; }
{ printf '%s\n' "${rows[@]}" >&"${log}"; } {log}>>run.log && trap "${ trap -P EXIT;}"$'\n'"rm -f -- run.lock" EXIT
```
- `Tmp.with` is a subshell, so cwd, options, traps, and the directory end with it, and errexit inside still fires `EXIT`
- One `jq` coprocess answers N queries for one fork, and a caller's `local -a Http=(Fake.http)` rebinds the dependency for its call tree
- `local GLOBSORT` inside `${| ...;}` scopes the sort to one glob, and `GLOBSORT` sorts by `mtime`, `size`, `numeric`, or a reversed `-` key
- `varredir_close` closes a `{log}` descriptor when its command ends, and `trap -P` prints a trap so a newline-joined one extends it
- `%(...)T`, `EPOCHREALTIME`, `BASH_MONOSECONDS`, and `SRANDOM` read clocks and randomness without forking

## [08]-[DENSITY]

Repeated declarations derive from one table:
```bash
declare -Ar Level=([debug]=10 [info]=20 [warn]=30 [error]=40)
eval "${ printf 'Log.%s() { ((%s < ${LOG_LEVEL:-20})) || printf "%%(%%FT%%T)T %%s\\n" -1 "$*" >&2; }\n' "${Level[@]@k}";}"
main() { "Cmd.${1:?${ compgen -A function Cmd.;}}" "${@:2}"; }
```
- `printf` over `"${Level[@]@k}"` writes one function per row, and each generated body returns 0 when it filters a message
- `main` dispatches by derived name, and `${1:?...}` prints the `Cmd.` registry only when the subcommand is absent
- `source -p "${LIB_PATH}" order.bash` loads a namespace module from its own search path and leaves `PATH` alone

Decorators rewrite a function through its own source:
```bash
Fn.wrap() { local _src=${ declare -f "$2";} && eval "$2.raw${_src#"$2"}" && eval "$2() { $1 $2.raw \"\$@\"; }"; }
Memo.call() { declare -gA Memo && local _k=${*@Q} && { [[ -v Memo[${_k}] ]] || { "$@" && Memo[${_k}]=${REPLY}; }; } && REPLY=${Memo[${_k}]}; }
Num.fib() { REPLY=$1 && (($1 < 2)) || REPLY=$((${| Num.fib $(($1 - 1));} + ${| Num.fib $(($1 - 2));})); }
Fn.wrap Memo.call Num.fib
```
- `Fn.wrap` renames a function to `.raw` and rebinds its name to a decorator, so recursion passes the decorator and `Num.fib 30` runs 31 bodies

## [09]-[SMELLS]

Each smell maps to the construct that removes it:

| [INDEX] | [SMELL]                                                     | [REBUILD]                                                          |
| :-----: | :---------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Schema table and arm function per variant                   | One table of arm expressions keyed by tag                          |
|  [02]   | Constructor, updater, and JSON reader per record type       | One regex schema read by `Rec.read`, `jq` `@sh` at the boundary    |
|  [03]   | Validator, parser, and field list restating one line format | One regex with its field names, every other form derived           |
|  [04]   | Parallel arrays, or values threaded through 5 signatures    | One record per entity, or caller `local`s read by scope            |
|  [05]   | Loop appending `${f##*/}` per item                          | `stems=("${files[@]##*/}")` then `"${stems[@]%.json}"`             |
|  [06]   | Lone `if [[ ${flag} ]]; then args+=(--x); fi`               | `args=(${flag:+--x})`                                              |
|  [07]   | `$((c ? a : b))` or `[[ c ]] && x=a \|\| x=b`               | `${t[c]}` index or `b + (c) * (a - b)`                             |
|  [08]   | `for` over stages or predicates on every call               | `Fn.def` compiling the chain once                                  |
|  [09]   | Shell loop over JSON fields or keyed lines                  | One `jq` filter (`reduce`, `group_by`, `paths`)                    |
|  [10]   | Hand-rolled job pool of `&`, `wait`, and counters           | `parallel -0 --halt` over NUL-delimited items                      |
|  [11]   | Global temp path and `trap cleanup EXIT` copied per file    | `Tmp.with` subshell bracket                                        |
|  [12]   | Near-identical `cat <<'EOF' >file` emitters                 | One `printf` template, one table row per file, one write in `main` |
|  [13]   | `$(cmd \|\| true)`, `a && b \|\| true`                      | Fault status consumed by `case`, or a defect left to ERR           |
|  [14]   | Nested `if` over pre-initialized empty variables            | One `&&` chain of total steps, `${x:?}` and `${x:-d}` expansions   |
|  [15]   | `{ [ a ] && ! [ b ]; } \|\| { ...; }` boolean soup          | One `[[ a && ! b \|\| c ]]`                                        |
|  [16]   | JSON assembled by a `printf` format                         | `jq -n '$ARGS.named'` with `--arg` and `--argjson`                 |
|  [17]   | `failed=1` mutated inside `while read`                      | `PIPESTATUS`, `parallel` failed count, or a fault list in `REPLY`  |
|  [18]   | `find \| while read` forking `grep` per item                | `[[ -v keep[${p##*/}] ]]` set lookup, one `rm --` over the array   |
|  [19]   | `x=$(f)` returning a scalar, `$?` read on the next line     | `${\| f;}` for a total `f`, `f \|\| case $? in` for a partial one  |
|  [20]   | `((count[k]++))` aborting on the first key                  | `declare -Ai count` and `count[${k}]+=1`                           |
|  [21]   | `$(date +%s)`, `$(basename "$p")`, `ls -t \| head -1`       | `${EPOCHSECONDS}`, `${p##*/}`, a `GLOBSORT=-mtime` glob            |
|  [22]   | `$(stat -f %z "$f")`, `$(date -j -f %F "$d" +%s)`           | `stat -A st "$f"` then `${st[size]}`, `${ strptime -f %F "$d";}`   |
|  [23]   | `declare -i n=${in}`, `((x == ${in}))`, `[[ ${in} -eq 0 ]]` | `[[ =~ ]]` first, as arithmetic runs `$(...)` in a subscript       |
