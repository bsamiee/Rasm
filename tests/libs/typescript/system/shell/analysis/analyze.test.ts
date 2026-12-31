import { assert, layer } from '@effect/vitest';
import type { Field } from '@rasm/shell/evaluation/field';
import type { Origin } from '@rasm/shell/evaluation/origin';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Arbitrary, Array, Effect, FileSystem, Match, Number, Option, Path, PlatformError, Predicate, Ref, Schema, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const printers = (origin: Origin): readonly string[] =>
    Match.value(origin).pipe(
        Match.tag('Substitution', ({ programs }) => programs),
        Match.tag('Variable', ({ origins }) => [...origins].flatMap(printers)),
        Match.orElse(() => []),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [GENERATORS]

const condition = Arbitrary.schema(Schema.Literals(['true', 'false', '[ "$x" = a ]', '[[ $x == b* ]]', '! [ -n "$x" ]', '[ "$i" -gt 1 ]', '((i > 1))', 'test "$#" -eq 2', '[ -e a.txt ]', 'h q']));

const statement = Arbitrary.schema(
    Schema.Literals([
        'x=a',
        'x="b c"',
        'x+=z',
        'x=$1',
        'unset x',
        'a=(p "q r")',
        'a+=(s)',
        'a+=t',
        'a[1]=u',
        'i=$((i+1))',
        '((i+=2))',
        'set -- a "b c" d',
        'shift',
        'cd dir',
        'cd ..',
        'break',
        'continue',
        'break 2',
        'continue 2',
        'x=p h "$x"',
        `x=m eval 'rec "$x"; y=$x'`,
        'rec "$?" "$y"',
        'readonly i',
        'local y=k',
        'return 1',
        'return',
        'exit 3',
        'set -e',
        'set +e',
        'set -f',
        'export x',
        'false',
        ': "${x:=new}"',
        'x=$(echo s)',
        'printf -v x "%s-%s" 1 "$i"',
        'read -r x y <<< "1 2"',
        'mapfile -t a <<< "m n"',
        `eval 'x=e; rec "$x"'`,
        `x=o /bin/sh -c 'rec "$x" "$0"'`,
        'h "$x"',
        'rec "$x" $x "${x:-d}" "${x#a}"',
        'rec "${a[@]}" "${a[1]}" "${#a[@]}"',
        'rec "$i" "$#" "$1"',
        'rec "$@" *.txt',
    ]),
);

const compound = (inner: Arbitrary.Arbitrary<string>) =>
    Arbitrary.map(Arbitrary.all([Arbitrary.schema(Schema.Literals(['if', 'for', 'count', 'while', 'subshell', 'block', 'function', 'case', 'list', 'plain'])), condition, Arbitrary.array(inner, { minLength: 1, maxLength: 3 }), Arbitrary.array(inner, { minLength: 1, maxLength: 2 })]), ([form, tested, first, second]) => {
        const body = first.join('; ');
        const other = second.join('; ');
        return {
            if: `if ${tested}; then ${body}; else ${other}; fi`,
            for: `for x in a "b c" $x; do ${body}; done && rec ended || rec failed`,
            count: `for ((; j<3; j++)); do ${body}; done`,
            while: `while [ $n -lt 3 ]; do n=$((n+1)); ${body}; done && rec ended || rec failed`,
            subshell: `( ${body} )`,
            block: `{ ${body}; } && { ${other}; }`,
            function: `f() { local x=l y="$x"; ${body}; rec "$y"; }; f p "$x"`,
            case: `case $x in a) ${body} ;; b*) ${other} ;; esac`,
            list: `${tested} && { ${body}; } || { ${other}; }`,
            plain: body,
        }[form];
    });

const scripts = statement.pipe(
    compound,
    compound,
    (part) => Arbitrary.array(part, { minLength: 1, maxLength: 3 }),
    Arbitrary.map((parts) => parts.join('\n')),
);

// --- [HARNESS]

const analyzeBesideRun = Effect.fnUntraced(function* (program: string, source: string, { startup, cwd, overrides }: { readonly startup?: string | undefined; readonly cwd?: string; readonly overrides?: Dialect['environment'] } = {}) {
    const [shell, { installedShell, start }] = yield* Effect.all([Shell, InstalledDialects]);
    const { dialect, environment } = yield* start(program, { startup });
    const directory = yield* FileSystem.FileSystem.use((fs) => fs.realPath(cwd ?? installedShell.workspace));
    const script = yield* shell.parse(source, { dialect, cwd: directory });
    const invocations = yield* script.invocations;
    const { exit, records } = yield* installedShell.run([dialect.binary, '-c', source, dialect.binary], { ...environment, ...overrides }, directory);
    const calls = invocations.filter((invocation) => invocation.runs('rec'));
    return { invocations, calls, exit, records, cwd: directory, after: script.after, unmatched: (candidates = invocations, files: ReadonlyMap<string, string> = new Map()) => installedShell.findUnmatched(records, { candidates, invocations, files }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('analyze', (it) => {
    // --- [COMMANDS]

    it.effect.each([
        { behavior: 'matches later case arms against the original subject', source: 'value=a; case $value in a) value=b; rec first ;;& b) rec unreachable ;; a) rec original ;; esac; rec "$value"' },
        { behavior: 'evaluates the arithmetic in a case subject once', source: 'i=0; case $((++i)) in 0) rec unreachable;; 1) rec arm "$i" ;; $((++i))) rec later;; esac; rec after "$i"' },
        { behavior: 'applies lastpipe assignments and the rightmost pipefail status', source: 'set -o pipefail; shopt -s lastpipe; saved=before; (exit 3) | (exit 7) | { saved=after; :; }; rec "$?" "$saved"; (exit 3) | (exit 5); rec "$?"; set +o pipefail; (exit 7) | true; rec "$?"' },
        { behavior: 'reduces function and subshell statuses to the low byte', source: 'f() { return 257; }; f || rec "$?"; (exit -- 256) && rec zero; (exit -2) || rec "$?"' },
        { behavior: 'runs only selected parameter operands and uses the last command substitution status', source: 'x=set; : "${x:+$(rec chosen)}"; a=$(false) b=${x:-$(rec skipped)} && rec unreachable || rec "$?"; a=$(false) b=$(true) && rec last' },
        { behavior: 'keeps substitution writes and status but isolates variables from the child', source: `x=old; a=$(x=child; echo 'rec from-child' >plan; false) b=<(true) || rec "$?" "$x"; . ./plan` },
        { behavior: 'exits only the shell that runs the substitution', source: '(x=${ exit 7; }; rec unreachable); rec "$?"; x=$(exit 5); rec "$?"; y=${ return 3; }; rec "$?"' },
        { behavior: 'resumes from the returning branch of a substitution', source: 'v=before; x=${ if [ -e absent ]; then v=other; exit 7; fi; return 3; }; rec "$?" "$v"' },
        { behavior: 'keeps the current shell and restores the local REPLY after preserving its newlines', source: 'x=outer; REPLY=saved; y=${ x=current; exec 7<<<here; }; z=${| REPLY=$\'reply\\n\\n\'; false; }; rec "$?" "$x" "$REPLY" "$z"; read -r -u7 value; rec "$value"' },
        { behavior: 'keeps holes in sparse arrays and counts only assigned elements', source: 'c=(p); c[2]=z; rec "${c[1]-none}" "${c[@]}" "${c[-1]}" "${#c[@]}"' },
        { behavior: 'reads the file written on the failed path of a conditional', source: 'if [ -e absent ]; then echo "rec success" >plan; true; else echo "rec failure" >plan; false; fi || . ./plan' },
        { behavior: 'stores printf output in a variable on success', source: 'if printf -v value -- "-%s" red blue; then rec "$value"; else rec unreachable; fi; unset value; rec "${value-gone}"' },
        { behavior: 'reads raw fields from a numbered descriptor to the delimiter', source: String.raw`if IFS=, read -r -u 3 -d : name count 3<<<'pea\r,7,8:ignored' <<<wrong; then rec "$name" "$count"; else rec unreachable; fi` },
        { behavior: 'distinguishes an empty line from EOF and clears the variable for both', source: `value=stale; if read -r value < /dev/null; then rec unreachable; else rec "$?" "$value"; fi; value=stale; read -r value <<< ''; rec "$?" "$value"` },
        { behavior: 'stops assigning at a read-only target and reports its position in the list', source: 'readonly locked=kept; last=prior; read first locked last <<< "one two three"; rec "$?" "$first" "$locked" "$last"; read first locked <<< "four five"; rec "$?" "$first" "$locked"' },
        { behavior: 'shares input between array and scalar reads through duplicate descriptors', source: 'exec 3<<<"skip:one:two:three:four" 4<&3; items=(kept); mapfile -t -d : -n 2 -s 1 -O 1 -u 3 items; readarray -d : -n 1 -u 4; read -u 3 last; rec "${items[@]}" "${MAPFILE[@]}" "$last"' },
        { behavior: 'rejects a zero callback quantum before changing the array or reading input', source: 'exec 3<<<one; a=(kept); mapfile -c 0 -u 3 a && rec unreachable; read -r -u 3 first; rec "${a[@]}" "$first"' },
        { behavior: 'counts escaped characters and shares the unread suffix with an unlimited array read', source: 'exec 3<<<"a\\ b:c:d"; read -N2 -u3 first; mapfile -t -d : -n 1 -u3 second; readarray -t -n 0 -d : -u3 rest; rec "$first" "${second[@]}" "${rest[@]}"' },
        { behavior: 'uses octal subscripts for assignments, indirect reads, builtin writes, tests and removal', source: 'a[010]=first; ref="a[010]"; rec "${!ref}"; printf -v "$ref" second; rec "${a[8]}" "${!a[@]}"; read -r "$ref" <<<third; test -v "$ref" && rec "${a[8]}"; unset "$ref"; rec "${a[8]-gone}"' },
        { behavior: 'restores integer coercion after a local variable shadows it', source: 'declare -i n=1+1; rec "$n"; f() { local n=1+1; rec "$n"; }; f; n+=2+1; rec "$n"; declare +i n; n=1+1; rec "$n"' },
        { behavior: 'continues in the parent after a nested shell exits', source: `/usr/bin/env child=yes /bin/sh -c 'rec "$child" "$1"; exit 3; rec unreachable' zero 'two words'; rec after` },
        { behavior: 'appends through a duplicate after reopening the original descriptor', source: String.raw`printf 'rec seed\n' > saved.sh; printf 'rec appended\n' 3>>saved.sh >&3 3>unused.sh; /bin/sh saved.sh; /bin/sh unused.sh` },
        { behavior: 'truncates the first file and writes to the last', source: String.raw`printf 'rec stale\n' > first.sh; printf 'rec final\n' > first.sh > last.sh; /bin/sh first.sh; /bin/sh last.sh` },
        { behavior: 'keeps printf assignment out of redirected stdout', source: String.raw`printf 'rec seed\n' > saved.sh; printf -v value '%s\n' 'rec leaked' >> saved.sh; rec "$value"; /bin/sh saved.sh` },
        { behavior: 'consumes the input even when the wrapped copy changes its contents', source: 'exec 3<<<"rec no"; /usr/bin/env cat -n <&3 > numbered.sh; /bin/sh numbered.sh; read -r -u3 more || rec end' },
        { behavior: 'skips an unreachable recursive call in a newly written script', source: `printf '[ -e none ] && /bin/sh again.sh; rec once' > again.sh; /bin/sh again.sh` },
        { behavior: 'keeps writes on an exiting path out of the script read after the branch', source: 'echo "rec original" > plan; if [ -e absent ]; then echo "rec replaced" > plan; exit; fi; . ./plan' },
        { behavior: 'preserves a script when both branches append the same command', source: 'echo "rec first" > plan; if [ -e absent ]; then echo "rec next" >> plan; else echo "rec next" >> plan; fi; . ./plan' },
        { behavior: 'advances a shared input once when either branch reads through a duplicate', source: String.raw`{ if [ -e absent ]; then read -r -u3 first; else read -r first <&4; fi; read -r -u3 next; rec "$first" "$next"; } 3<<<$'one\ntwo\nthree' 4<&3` },
        { behavior: 'restores a temporary input and advances both exec descriptors through EOF', source: String.raw`exec 3<<<$'one\ntwo\nthree' 4<&3; read -r first <&4; read -r -u3 temporary 3<<<local; read -r -u3 next; exec 3<&-; read -r -u4 last; read -r -u4 end; rec "$first" "$temporary" "$next" "$last" "$?"` },
        { behavior: 'writes through an exec duplicate after closing its original', source: 'exec 3>plan 4>&3; echo "rec first" >&3; exec 3>&-; echo "rec second" >&4; exec 4>&-; . ./plan' },
        { behavior: 'forgets the contents of a removed script', source: 'echo "rec obsolete" > plan; find plan -delete || exit 1; . ./plan; rec after' },
        { behavior: 'forgets a script removed by a wrapped command', source: 'echo "rec obsolete" > plan; /usr/bin/env rm plan || exit 1; . ./plan; rec after' },
    ])(
        '$behavior as Bash does',
        Effect.fnUntraced(function* ({ source }) {
            const cwd = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const { calls, exit, records } = yield* analyzeBesideRun('bash', source, { cwd });
            assert.strictEqual(exit, 0);
            assert.isNotEmpty(records);
            assert.deepStrictEqual(
                calls.map(({ args }) => Option.getOrNull(args)),
                records.map(Struct.get('args')),
            );
        }),
    );

    it.effect.each([
        { shell: 'bash', source: 'coproc rec worker < /dev/null; rec async & wait; rec fg' },
        { shell: 'zsh', source: 'rec worker &!\nrec async &|\nrec fg' },
    ])(
        'distinguishes background and foreground calls in $shell for $source',
        Effect.fnUntraced(function* ({ shell, source }) {
            const { calls } = yield* analyzeBesideRun(shell, source);
            assert.deepStrictEqual(
                calls.map((call) => [call.operand(), call.background]),
                [
                    [Option.some('worker'), true],
                    [Option.some('async'), true],
                    [Option.some('fg'), false],
                ],
            );
        }),
    );

    // --- [DESCRIPTORS]

    it.effect(
        'stops before opening the next output when a substitution exits the current shell',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { invocations, after, exit, cwd } = yield* analyzeBesideRun('bash', 'x=${ exit 7; }; echo unreachable >out', { cwd: yield* fs.makeTempDirectoryScoped() });
            assert.strictEqual(exit, 7);
            assert.deepStrictEqual(yield* after, Option.none());
            assert.deepStrictEqual(invocations.flatMap(Struct.get('writes')), []);
            assert.deepStrictEqual(yield* fs.readDirectory(cwd), []);
        }),
    );

    it.effect.each([
        { source: 'rec early 3<<<old <&3 3<<<new; rec late 3<<<old 3<<<new <&3', inputs: ['old\n', 'new\n'] },
        { source: 'rec saved 3<<<saved <&3 3<&-; rec closed 3<<<lost <&3 0<&-; rec empty < /dev/null', inputs: ['saved\n', null, ''] },
        { source: `{ f() { rec function <&3; }; f 3<<<local; /bin/sh -c 'rec nested <&3' 3<<<child; rec restored <&3; } 3<<<outer`, inputs: ['local\n', 'child\n', 'outer\n'] },
    ])(
        'resolves each input in redirect order for $source',
        Effect.fnUntraced(function* ({ source, inputs }) {
            const { calls, exit, records } = yield* analyzeBesideRun('bash', source);
            assert.deepStrictEqual([exit, records.map(Struct.get('input'))], [0, inputs.map((input) => input ?? '')]);
            assert.deepStrictEqual(
                calls.map(({ args }) => Option.getOrThrow(args)),
                records.map(Struct.get('args')),
            );
            assert.deepStrictEqual(
                calls.map(({ stdin }) => (stdin._tag === 'Text' ? Option.getOrThrow(stdin.text) : stdin._tag)),
                inputs.map((input) => input ?? 'Closed'),
            );
        }),
    );

    it.effect(
        'keeps only the files opened before an ambiguous redirect and skips the failed command',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const source = 'x=old; x=new >"$x"; x=temp : >"$x.cmd"; i=0; printf %s "$((++i))" >"$((++i))" >"$i-end" >{left,right} >ignored || rec failed "$i"';
            const { calls, invocations, records, cwd, exit } = yield* analyzeBesideRun('bash', source, { cwd: yield* fs.makeTempDirectoryScoped() });
            const opened = invocations.flatMap(({ writes }) => writes.map(({ text }) => path.relative(cwd, Option.getOrThrow(text))));
            assert.deepStrictEqual([exit, records.map(Struct.get('args'))], [0, [['failed', '2']]]);
            assert.deepStrictEqual(opened, ['new', 'new.cmd', '2', '2-end']);
            assert.deepStrictEqual(opened.toSorted(), (yield* fs.readDirectory(cwd)).toSorted());
            assert.deepStrictEqual(
                invocations.filter((call) => call.runs('printf')),
                [],
            );
            assert.deepStrictEqual(
                calls.map(({ args }) => Option.getOrThrow(args)),
                records.map(Struct.get('args')),
            );
        }),
    );

    it.effect(
        'allows either cursor when only one branch duplicates a descriptor and preserves independent input',
        Effect.fnUntraced(function* () {
            const { installedShell, standard } = yield* InstalledDialects;
            const source = String.raw`exec 5<<<kept; exec 3<<<$'one\ntwo'; if [ -e absent ]; then exec 4<&3; else exec 4<<<other; fi; read -r -u4 first; read -r -u3 next; read -r -u5 other; rec "$first" "$next" "$other"`;
            const cwd = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const separate = yield* analyzeBesideRun('bash', source, { cwd });
            const shared = yield* installedShell.run([standard.bash.binary, '-c', `: > absent; ${source}`], {}, separate.cwd);
            assert.deepStrictEqual(
                [separate, shared].map(({ exit, records }) => [exit, records.map(Struct.get('args'))]),
                [
                    [0, [['other', 'one', 'kept']]],
                    [0, [['one', 'two', 'kept']]],
                ],
            );
            assert.deepStrictEqual(
                separate.calls.map(({ words }) => words.slice(1).map(({ text }) => Option.getOrNull(text))),
                [[null, null, 'kept']],
            );
            assert.deepStrictEqual(installedShell.findUnmatched([...separate.records, ...shared.records], { candidates: separate.calls, invocations: separate.invocations, files: new Map() }), []);
        }),
    );

    it.effect(
        'connects each reader only to the outputs still feeding its own pipeline',
        Effect.fnUntraced(function* () {
            const source = 'echo saved | rec 3<&0 </dev/null <&3; echo bypassed | rec 3<&0 </dev/null; echo redirected >/dev/null | rec; echo stderr 2>&1 >/dev/null | rec; echo both 2>&1 >/dev/null |& rec';
            const { invocations, calls, exit, records } = yield* analyzeBesideRun('bash', source);
            const upstream = invocations.filter((call) => call.runs('echo'));
            assert.deepStrictEqual([exit, records.map(Struct.get('input'))], [0, ['saved\n', '', '', '', '']]);
            assert.deepStrictEqual(
                calls.map((call) => [call.stdin._tag, upstream.filter((producer) => producer.feeds(call)).map((producer) => Option.getOrThrow(producer.operand()))]),
                [
                    ['Piped', ['saved']],
                    ['Text', []],
                    ['Piped', []],
                    ['Piped', ['stderr']],
                    ['Piped', []],
                ],
            );
        }),
    );

    // --- [DIALECTS]

    it.effect.each<{ readonly shell: string; readonly source: string; readonly startup?: string }>([
        ...['bash', 'zsh'].map((shell) => ({ shell, startup: 'typeset -i n=3', source: 'n=1+1; rec "$n"' })),
        { shell: 'bash', source: 'x=/safe; y=/safe; for i in 1 2 3; do rec -rf "$y"; y=$x; x=/; done' },
        { shell: 'bash', source: 'command cd dir && rec in; builtin cd ..; rec out; cd /tmp && rec absolute; if false; then rec no; else rec yes; fi; case x in x) rec case;; *) rec other;; esac' },
        { shell: 'zsh', startup: `alias ll='rec -l' quiet='rec q'; alias -g G=mid; alias -s txt=rec`, source: 'll a\nquiet G\nx.txt' },
        { shell: 'zsh', startup: `alias rec='rec -x'`, source: 'rec a' },
        { shell: 'bash', source: `x=1; export y=2; z=3 /bin/sh -c 'rec "$x" "$y" "$z" "$0" "$1"' zero one` },
        { shell: 'zsh', source: `/bin/sh -c 'x="a b"; rec $x'; x="a b"; rec $x` },
        { shell: 'bash', source: 'f() { rec f; }; g() { rec g; }; h() { rec h; }; h=1; unset -f f; unset g h; f; g; h; unset h; h; rec end' },
        { shell: 'bash', source: 'f() { export X=in; local L=in; rec "$1" "$L"; }; L=out; f a; rec "$X" "$L"' },
        { shell: 'bash', source: 'x=1; f() { local x; rec "$x"; local -a l; l+=(z); rec "${l[@]}"; }; f; rec "$x"' },
        { shell: 'zsh', source: 'x=1; f() { local x y=3; rec "$x" $y; }; f; rec "$x" "$y"' },
        { shell: 'bash', source: 'case a in a) false ;& esac || rec fallen; case a in a) false ;;& b) rec no;; esac || rec resumed; [ ! -n "" ] && rec negated; x=; [[ -v x && ! -v nope && ! -o errexit ]] && rec set; [ "$nope" ] && rec no; [ 010 -eq 10 ] && rec decimal' },
        { shell: 'dash', source: 'x=1; f() { local x; rec "$x"; }; f; export Y=2; readonly Z=3; rec "$Y" "$Z"' },
        { shell: 'bash', source: 'set -- red green blue; shift 2; rec "$@"; shift 2 || rec "$@"; shift && rec "$#"; set r s; rec "$@"' },
        { shell: 'bash', source: 'a=(1 "b c" ""); a+=(d); rec "${a[@]}"; rec "${a[1]}" "${a[9]-none}" "${#a[@]}" "$a"; rec "${a[@]:1:2}" "${a[*]}"' },
        { shell: 'bash', source: 'a=(1 2 3); a+=x; rec "${a[@]}"; a=y; a[3]=z; a[1]+=w; rec "${a[@]}"' },
        { shell: 'zsh', source: 'a=(1 2 3); a+=x; a[2]=t; rec $a "${a[1]}"; a=y; rec "$a"; typeset -a e; rec "${e[@]}" "${u[@]}"' },
        { shell: 'bash', source: 'files=(x "y z"); for f in "${files[@]}"; do rec "$f"; done; rec "$f"' },
        { shell: 'bash', source: 'for ((i=0; i<3; i++)); do rec "$i"; done; rec "end $i"' },
        { shell: 'bash', source: 'i=0; while [ "$i" -lt 2 ]; do rec "$i"; i=$((i+1)); done && rec after; until ((i == 0)); do ((i--)); rec "$i"; done' },
        { shell: 'bash', source: 'while true; do n=x$n; rec "$n"; [ "$n" = xxx ] && break; done; rec done' },
        { shell: 'bash', source: 'while false; do rec no; done && rec while; until true; do rec no; done && rec until' },
        { shell: 'zsh', source: 'repeat 2 do rec repeated; done' },
        { shell: 'zsh', source: 'for a b in 1 2 3; do rec "$a" "$b"; done; rec "$a" "$b"' },
        { shell: 'bash', source: 'for n in first second; do rec break "$n"; break; rec no; done; for n in first second; do rec continue "$n"; continue; rec no; done; rec done' },
        ...['bash', 'zsh', 'dash'].flatMap((shell) => [
            { shell, source: 'x=0; f() { local x=1 y=$x; rec "$x" "$y"; x=2; }; f; export x=3 z=$x; rec "$x" "$z"; none=; x=4 $none; rec "$x"' },
            { shell, source: 'f() { return 3; }; f; rec "$?"; for q in 1 2; do false; done || rec last; for q in 1; do false; continue; done && rec continued; i=0; while [ "$i" -lt 2 ]; do i=$((i+1)); false; done || rec looped; case a in a) false;; esac || rec chosen' },
            { shell, source: 'x=1; for a in 1 2; do for b in 1 2; do break 2; done; x=2; done; rec "$x$a$b"; for a in 1 2; do while :; do continue 5; done; x=3; done; rec "$x$a"; for a in 1 2; do while break 2; do :; done; rec no; done; rec "$a"' },
            { shell, source: 'f() { rec "$x"; x=3; }; x=9; x=1 f; rec "$x"; unset y; y=2 f; rec "${y-unset}"; x=1 true; x=4 cd dir; rec "$x"; f() { x=5 g; rec "$x"; }; g() { rec "$x"; x=6; }; f' },
            { shell, source: 'false; for q in 1 2; do rec "$?"; false; done; case a in a) rec "$?"; esac; false; case a in b) ;; esac; rec "$?"; ! true; rec "$?"; f() { return; }; false; f; rec "$?"' },
            { shell, source: 'readonly r=1; (r=2; rec no); rec "$r"; r=2; rec no' },
            { shell, source: 'f() { local x=$1 y=~; export X=$1; readonly z=$1; rec "$x" "$X" "$z"; [ "$y" = "~" ] || rec home; }; f "b c"; [ a = b ] || if false; then rec no; else rec "$?"; fi' },
        ]),
        { shell: 'dash', source: 'x=9; x=1 eval \'rec "$x"; x=2\'; rec "$x"; x=3 :; rec "$x"; for x in 1 2; do ( break; rec no ); rec "$x"; done; ( shift 9; rec no ) || rec shifted; local x=5; rec no' },
        { shell: 'bash', source: 'x=9; x=1 eval \'rec "$x"; x=2\'; rec "$x"; local x=3 || rec "$x"; local -a l=(z); rec "${l[0]}"; f() { local x=4; local x; rec "$x"; }; f; readonly r=1; r=2 true; f() { local r=3; rec "$r"; }; f; ((r++)) || rec "$r"' },
        { shell: 'bash', source: 'f() { break; rec in; }; for x in 1 2; do f; ( break; rec sub ); rec "$x"; done; break; rec end' },
        { shell: 'zsh', source: 'f() { break; rec no; }; for x in 1 2; do rec "$x"; f; rec no; done; true; ( continue ) || rec end' },
        { shell: 'bash', source: 'case a in a) rec first ;& b) rec second ;; esac' },
        { shell: 'bash', source: 'x=a; if [ "$x" = b ]; then rec no; else rec yes; fi; [[ $x == a* && -n $x ]] && rec match; [[ -z $x || $x != a ]] || rec neither' },
        { shell: 'zsh', source: 'i=3; [[ $i -le 3 ]] && rec le; [[ i -gt 3 ]] && rec gt; [ "$i" -ge 4 ] || rec under; test -n "" || rec empty' },
        { shell: 'bash', source: '((j=5, j>9)) || rec "$j"; let k=2+3 k==5 && rec "$k"; ((1/0)) || rec refused; ((unset)) || rec zero' },
        { shell: 'zsh', source: '{ rec tried; } always { rec cleanup; }' },
        { shell: 'bash', source: 'f() { rec inside; return; rec no; }; f; rec outside; exit; rec no' },
        { shell: 'bash', source: 'f() { return 1; }; f && rec no; g() { return 0; }; g || rec no; (exit 3) && rec no; (exit 0) || rec no; return 1; rec end' },
        { shell: 'bash', source: '( exec rec replaced; rec no ); rec after' },
        { shell: 'bash', source: 'set -euo pipefail; false && rec no; ! { false; rec one; }; (exit 1) || rec two; false | true; rec no' },
        { shell: 'dash', source: 'set -e; f() { false; rec in; }; f || :; rec b; f; rec no' },
        { shell: 'bash', source: 'set -u; rec a; rec "$nope"; rec no' },
        { shell: 'bash', source: `/bin/sh -euc 'rec a; false; rec no'; rec b` },
        { shell: 'bash', startup: 'set -o pipefail', source: 'false | true || rec recovered; set +o pipefail; false | true || rec no' },
        { shell: 'zsh', source: 'x="a b"; setopt SH_WORD_SPLIT; rec $x; unsetopt shwordsplit; rec $x; set -F; rec /*; setopt no_equals; rec =rec' },
        { shell: 'bash', source: 'set -f; rec /*; set +f; set -o noglob; rec /et*; shopt -u extglob; rec *' },
    ])(
        'states the distinct calls $shell makes for $source',
        Effect.fnUntraced(function* ({ shell, source, startup }) {
            const { calls, records } = yield* analyzeBesideRun(shell, source, { startup });
            assert.isNotEmpty(records);
            assert.deepStrictEqual(Array.dedupe(calls.map((call) => ({ cwd: Option.getOrNull(call.cwd), args: Option.getOrNull(call.args) }))), Array.dedupe(records.map(Struct.pick(['cwd', 'args']))));
        }),
    );

    it.effect(
        'follows pushd into a known directory and leaves the directory after popd unknown',
        Effect.fnUntraced(function* () {
            const path = yield* Path.Path;
            const { calls, records, cwd } = yield* analyzeBesideRun('bash', 'pushd dir; rec inside; popd; rec outside');
            const directory = path.join(cwd, 'dir');
            assert.deepStrictEqual(records.map(Struct.get('cwd')), [directory, cwd]);
            assert.deepStrictEqual(calls.map(Struct.get('cwd')), [Option.some(directory), Option.none()]);
        }),
    );

    // --- [WRAPPERS]

    it.effect(
        'shares the input offset with a wrapped copy and reports its redirect once',
        Effect.fnUntraced(function* () {
            const cwd = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const { calls, invocations, records } = yield* analyzeBesideRun('bash', 'exec 3<<<"rec copied"; /usr/bin/env cat <&3 >plan; . ./plan; read -r -u3 more || rec empty', { cwd });
            assert.deepStrictEqual(records.map(Struct.get('args')), [['copied'], ['empty']]);
            assert.deepStrictEqual(
                calls.map(({ args }) => Option.getOrNull(args)),
                records.map(Struct.get('args')),
            );
            assert.deepStrictEqual(
                invocations.flatMap((call) => call.writes.map(() => call.label)),
                ['env'],
            );
        }),
    );

    it.effect.each<{ readonly shell: string; readonly source: string | ((paths: { readonly file: string; readonly dir: string }) => string); readonly wrapper?: string; readonly printers?: readonly string[] }>([
        { shell: 'bash', source: 'eval "rec ev"; rec $(rec inner) | rec piped', printers: ['rec'] },
        { shell: 'zsh', source: 'echo 1 | read v; rec "$v"' },
        { shell: 'bash', source: '/usr/bin/env X=1 rec env', wrapper: 'env' },
        { shell: 'bash', source: `/bin/sh -c 'rec nested; rec "two words"'`, wrapper: 'sh' },
        { shell: 'zsh', source: `ssh host 'rec remote'`, wrapper: 'ssh' },
        ...['ssh -p 22 h rec "a b" c', 'ssh h -p 22 rec b', 'ssh h -- rec c', 'ssh h rec -l x -p', 'ssh -- h rec d', `cd /; ssh -4 h 'cd /usr && rec "$PWD"'`, `export Y=1; ssh h 'rec "<$Y>"'`].map((source) => ({ shell: 'bash', source, wrapper: 'ssh' })),
        { shell: 'bash', source: `/bin/sh <<'EOF'\nrec heredoc\nEOF`, wrapper: 'sh' },
        { shell: 'bash', source: `/usr/bin/env /bin/sh -c 'rec deep'`, wrapper: 'sh' },
        { shell: 'bash', source: 'find . -maxdepth 0 -exec rec found {} +', wrapper: 'find' },
        { shell: 'bash', source: ({ file }) => `/bin/sh ${file} one`, wrapper: 'sourced' },
        { shell: 'bash', source: ({ dir }) => `cat > ${dir}/w.sh <<'EOF'\nrec written "$1"\nEOF\n/bin/sh ${dir}/w.sh two`, wrapper: 'w.sh' },
        { shell: 'bash', source: ({ dir }) => String.raw`printf '%s %s\n' rec printed > ${dir}/p.sh && /bin/sh ${dir}/p.sh`, wrapper: 'p.sh' },
        { shell: 'bash', source: ({ file }) => `f() { . ${file} one; rec "$v" "$1"; }; f a` },
        { shell: 'bash', source: 'echo p | { rec sorted | rec head; } | rec count' },
        { shell: 'bash', source: ({ file }) => `rec h <<'EOF'\nhd\nEOF\nrec f < ${file}; rec n < /dev/null; { rec g; } < ${file}; while rec w; do break; done <<< 'ws'; rec bg & wait` },
        { shell: 'bash', source: 'T=$(rec made); for d in "$T"; do f() { local u="$1"; export E="$u"; rec "$u" "$E"; }; f "$d"; done', printers: ['rec'] },
        { shell: 'bash', source: ({ file }) => `f() { rec fn; }; f <<< 'fs'; rec $(rec sub) <<< 'x'; if rec c <<< 'ci'; then rec t; fi < ${file}; case a in a) rec arm;; esac <<< 'ca'; /bin/sh -c 'rec inner' <<< 'ns'`, printers: ['rec'] },
        ...['a.txt', 'none'].map((path) => ({ shell: 'bash', source: `if [ -e ${path} ]; then x=a; set -f; else x=b; fi; export y=$x; case $x in a) rec A "$y";; b) rec B "$y";; esac; rec *.txt` })),
        { shell: 'bash', source: 'case .. in *.) rec dots;; esac' },
        { shell: 'bash', source: 'a=(p); : "${a[1]:=x}"; rec "${a[1]}" assigned; b=(p); ((b[0]=5)); rec "${b[0]}" arithmetic' },
        { shell: 'bash', source: "rec tabbed <<-EOF\n\t\tone\n\ttwo\n\tEOF\n/bin/sh <<-'EOF' >&2\n\trec nested\n\tEOF\nrec err >&2 <<< fed" },
        { shell: 'bash', source: 'select x in p q; do rec "$x" < /dev/null; break; done <<< 2' },
        { shell: 'bash', source: `echo one | rec a; /bin/sh -c 'echo two | rec b'` },
        { shell: 'bash', source: 'mapfile -t f <<< "a b"; rec "${f[@]}"; while getopts ab: o -b v; do rec "$o" "$OPTARG"; done' },
        { shell: 'bash', source: 'shopt -s nocasematch; case A in a) rec ci;; *) rec cs;; esac; [[ xAy == *a* ]] && rec glob; declare -u U=abc; declare -i n=1+1; rec "$U" "$n"' },
    ])(
        'covers the calls and input observed when $shell runs $source',
        Effect.fnUntraced(function* ({ shell, source, wrapper, printers: expected = [] }) {
            const [installedShell, path] = yield* Effect.all([InstalledShell, Path.Path]);
            const body = 'v=sourced\nrec file "$1" "$0"\n';
            const { command, files } = yield* Predicate.isFunction(source) ? Effect.map(installedShell.write('sourced', body), (file) => ({ command: source({ file, dir: path.dirname(file) }), files: new Map([[file, body]]) })) : Effect.succeed({ command: source, files: new Map<string, string>() });
            const overrides = wrapper === 'ssh' ? yield* installedShell.ssh : {};
            const { invocations, records, unmatched } = yield* analyzeBesideRun(shell, command, { overrides });
            const candidates = invocations.filter(({ contexts: [closest] }) => wrapper === undefined || (closest?._tag === 'Wrapper' && closest.name === wrapper) || (closest?._tag === 'File' && closest.path.endsWith(`/${wrapper}`)));
            const printed: readonly string[] = Array.dedupe(candidates.flatMap(({ words }) => words.flatMap(({ field }) => [...field.origins].flatMap(printers))));
            assert.isNotEmpty(records);
            assert.deepStrictEqual(candidates.filter(({ host, cwd }) => host._tag === 'Local' && Option.isNone(cwd)).map(Struct.get('label')), []);
            assert.deepStrictEqual(unmatched(candidates, files), []);
            assert.deepStrictEqual(invocations.filter(({ opaque, program }) => opaque && program._tag === 'External' && program.name === wrapper).map(Struct.get('label')), []);
            assert.deepStrictEqual(printed, expected);
        }),
    );

    it.effect.each([
        { source: 'docker exec c rm /data', host: 'c', deletes: ['/data'] },
        { source: 'docker run --rm -w /w image rm data', host: 'image', deletes: ['/w/data'] },
        { source: 'docker compose exec web rm data', host: 'web', deletes: ['<Variable>/data'] },
        { source: 'kubectl exec pod -c c -- rm /data', host: 'pod', deletes: ['/data'] },
        { source: 'chroot /mnt rm /data', host: '/mnt', deletes: ['/data'] },
        { source: `ssh h 'cd /srv && rm "$APP" data'`, host: 'h', deletes: ['<Variable>', '/srv/data'] },
        { source: `sudo Y=/y sh -c 'rm "$Y" "$APP" data'`, deletes: ['/y', '<Variable>', '/tmp/data'] },
        { source: `sudo -E sh -c 'rm "$APP"'`, deletes: ['/app'] },
        { source: `su root -c 'rm "$APP" data'`, deletes: ['<Variable>', '/tmp/data'] },
        { source: `doas sh -c 'rm "$APP"'`, deletes: ['<Variable>'] },
    ])(
        'states that $source deletes $deletes on $host',
        Effect.fnUntraced(function* ({ source, host, deletes }) {
            const { parse } = yield* Shell;
            const cwd = '/tmp';
            const calls = yield* Effect.flatMap(parse(source, { dialect: Dialect.of('bash', { environment: { APP: '/app', PWD: cwd } }), cwd }), Struct.get('invocations'));
            assert.deepStrictEqual(
                calls.filter((call) => call.runs('rm')).map((call) => [call.host._tag === 'Remote' ? call.host.name.toString() : undefined, call.deletes.map((path) => path.toString())]),
                [[host, deletes]],
            );
        }),
    );

    // --- [UNCERTAINTY]

    it.effect.each([
        { source: 'n=3; if [ -e absent ]; then declare -i n; fi; n=2; rec "$n"; n+=1; rec "$n"; n=1+1; rec "$n"', expected: [['2'], null, null] },
        { source: 'x=1; rec "$x"; declare -n r=x; r=9; rec "$x"', expected: [['1'], null] },
        { source: `x=1; eval "$(printf 'x=2')"; rec "$x"; rec end`, expected: [null, ['end']] },
        { source: 'echo value=original > plan; if [ -e absent ]; then echo value=replaced > plan; else . ./plan; rec before "$value"; fi; . ./plan; rec after "$value"', expected: [['before', 'original'], null] },
        { source: String.raw`{ if [ -e absent ]; then read -r -u3 skip; fi; read -r next <&4; rec "$next"; read -r -u5 other; rec "$other"; } 3<<<$'one\ntwo' 4<&3 5<<<independent`, expected: [null, ['independent']] },
    ])(
        'distinguishes resolved arguments from unknown ones in $source',
        Effect.fnUntraced(function* ({ source, expected }) {
            const cwd = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const { calls, records, unmatched } = yield* analyzeBesideRun('bash', source, { cwd });
            assert.lengthOf(records, expected.length);
            assert.deepStrictEqual(
                calls.map(({ args }) => Option.getOrNull(args)),
                expected,
            );
            assert.deepStrictEqual(unmatched(), []);
        }),
    );

    it.effect.each([
        { body: 'rec told', opaque: false, args: [['told']] },
        { body: 'rec told\0', opaque: true, args: [] },
    ])(
        'sets opaque=$opaque for a script containing $body',
        Effect.fnUntraced(function* ({ body, opaque, args }) {
            const file = yield* InstalledShell.use((installed) => installed.write('script', body));
            const { invocations, calls } = yield* analyzeBesideRun('bash', `/bin/sh ${file}`);
            assert.deepStrictEqual([invocations.filter((invocation) => invocation.runs('sh')).map(Struct.get('opaque')), Array.getSomes(calls.map(Struct.get('args')))], [[opaque], args]);
        }),
    );

    it.effect(
        'keeps both function and external candidates after an unresolved eval',
        Effect.fnUntraced(function* () {
            const { invocations, records } = yield* analyzeBesideRun('bash', `f() { rec old; }; f; eval "$(printf 'f() { rec new; }')"; f`);
            const programs = invocations.filter((invocation) => invocation.runs('f')).map(({ program }) => program._tag);
            assert.deepStrictEqual(records.map(Struct.get('args')), [['old'], ['new']]);
            assert.deepStrictEqual(programs, ['Function', 'Function', 'External']);
        }),
    );

    it.effect(
        'reports a recursive call once and covers the observed invocations',
        Effect.fnUntraced(function* () {
            const { invocations, records, unmatched } = yield* analyzeBesideRun('bash', 'f() { rec step; if [ "$1" = one ]; then f two; fi; }; f one');
            assert.deepStrictEqual(records.map(Struct.get('args')), [['step'], ['step']]);
            assert.deepStrictEqual(unmatched(), []);
            assert.deepStrictEqual(
                invocations.flatMap(({ program }) => (program._tag === 'Unknown' ? [program.origin._tag] : [])),
                ['Recursion'],
            );
        }),
    );

    // --- [LOOPS]

    it.effect.each([
        { source: 'for a in {1..40}; do for b in {1..40}; do for c in {1..40}; do cd /w; done; done; done' },
        { source: 'x=$(date); y=$(date); while true; do x="$x$y"; y="$y$x"; cd /w; done' },
        { source: 'while true; do i=$((i+1)); cd /w; done' },
        { source: 'f() { for x; do local y=$x; cd "$y"; done; }; f $(ls) a' },
    ])(
        'bounds directory lookups for $source under default and custom loop limits',
        Effect.fnUntraced(function* ({ source }) {
            const [lookups, { standard }] = yield* Effect.all([Ref.make(0), InstalledDialects]);
            const counted = FileSystem.makeNoop({ stat: (path) => Effect.andThen(Ref.update(lookups, Number.increment), PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'stat', pathOrDescriptor: path })) });
            const spend = Effect.fnUntraced(function* (options: { readonly maxLoopedCommands?: number }) {
                const shell = yield* Effect.provideService(Shell.make({ processor, ...options }), FileSystem.FileSystem, counted);
                yield* Effect.flatMap(shell.parse(source, { dialect: standard.bash }), Struct.get('invocations'));
                return yield* Ref.getAndSet(lookups, 0);
            });
            assert.isAtMost(yield* spend({}), 2048);
            assert.isAtMost(yield* spend({ maxLoopedCommands: 32 }), 64);
        }),
    );

    // --- [COVERAGE]

    it.effect.prop(
        'covers calls observed in generated compound shell programs',
        { shell: Schema.Literals(['bash', 'zsh']), source: scripts },
        Effect.fnUntraced(function* ({ shell, source }) {
            const program = `i=0; j=0; n=0; h() { rec h "$1" "$x"; x=h$i; return "$i"; }; ${source}`;
            const { unmatched } = yield* analyzeBesideRun(shell, program);
            assert.deepStrictEqual(unmatched(), [], program);
        }),
        { arbitrary: { runs: 60, seed: 2026 } },
    );

    // --- [ARGUMENTS]

    it.layer(Shell.layer({ processor, programs: [{ name: 'rec', flags: '-r -o|--out=', values: { '-o': { roles: ['write'] } }, operands: [{ roles: ['delete'], count: 'rest', isRecursive: true }], abbreviates: true }] }))('with caller-defined flags and operands', (extended) => {
        extended.effect.each([
            { shell: 'bash', source: 'cd dir && rec -r -o out --out=o2 -- a -b < ../a.txt > log', args: ['-r', '-o', 'out', '--out=o2', '--', 'a', '-b'], deletes: ['a', '-b'], writes: ['out', 'o2', 'log'], reads: ['../a.txt'], opaque: false },
            { shell: 'zsh', source: 'f=c.txt; rec -ro"$f" --o=o2 x y', args: ['-roc.txt', '--o=o2', 'x', 'y'], deletes: ['x', 'y'], writes: ['c.txt', 'o2'], reads: [], opaque: false },
            { shell: 'bash', source: 'rec --unknown z -r w >> log', args: ['--unknown', 'z', '-r', 'w'], deletes: ['z', 'w'], writes: ['log'], reads: [], opaque: true },
        ])(
            '$shell binds $source to the paths the real program receives',
            Effect.fnUntraced(function* ({ shell, source, args, deletes, writes, reads, opaque }) {
                const path = yield* Path.Path;
                const { calls, records, unmatched } = yield* analyzeBesideRun(shell, source);
                const resolve = (names: readonly string[]) => records.flatMap(({ cwd }) => names.map((name) => path.resolve(cwd, name)));
                const texts = (fields: readonly Field[]) => fields.flatMap(({ text }) => Option.toArray(text));
                assert.deepStrictEqual(records.map(Struct.get('args')), [args]);
                assert.deepStrictEqual(unmatched(), []);
                assert.deepStrictEqual(
                    calls.map((invocation) => ({ deletes: texts(invocation.deletes), writes: texts(invocation.writes), reads: texts(invocation.reads), recursive: invocation.hasFlag('-r'), opaque: invocation.opaque })),
                    [{ deletes: resolve(deletes), writes: resolve(writes), reads: resolve(reads), recursive: true, opaque }],
                );
            }),
        );
    });
});
