import { assert, layer } from '@effect/vitest';
import type { Invocation } from '@rasm/shell/analysis/invocation';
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

// --- [SHELL]

const analyzeBesideRun = Effect.fnUntraced(function* (program: string, source: string, { startup, cwd, overrides }: { readonly startup?: string | undefined; readonly cwd?: string; readonly overrides?: Dialect['environment'] } = {}) {
    const [shell, { installedShell, start }] = yield* Effect.all([Shell, InstalledDialects]);
    const { dialect, environment } = yield* start(program, { startup });
    const directory = yield* FileSystem.FileSystem.use((fs) => fs.realPath(cwd ?? installedShell.workspace));
    const script = yield* shell.parse(source, { dialect, cwd: directory });
    const invocations = yield* script.invocations;
    const { exit, records } = yield* installedShell.run([dialect.binary, '-c', source, dialect.binary], { ...environment, ...overrides }, directory);
    const calls = invocations.filter((invocation) => invocation.runs('rec'));
    return { invocations, calls, exit, records, cwd: directory, unmatched: (candidates = invocations, files: ReadonlyMap<string, string> = new Map()) => installedShell.findUnmatched(records, { candidates, invocations, files }) };
});

// --- [PROGRAMS]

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
const condition = Arbitrary.schema(Schema.Literals(['true', 'false', '[ "$x" = a ]', '[[ $x == b* ]]', '! [ -n "$x" ]', '[ "$i" -gt 1 ]', '((i > 1))', 'test "$#" -eq 2', '[ -e a.txt ]', 'h q']));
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

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('analyze', (it) => {
    // --- [COMMANDS]

    it.effect.each([
        { behavior: 'matches later case arms against the original subject', source: 'value=a; case $value in a) value=b; rec first ;;& b) rec unreachable ;; a) rec original ;; esac; rec "$value"', args: [['first'], ['original'], ['b']] },
        {
            behavior: 'evaluates the arithmetic in a case subject once',
            source: 'i=0; case $((++i)) in 0) rec unreachable;; 1) rec arm "$i" ;; $((++i))) rec later;; esac; rec after "$i"',
            args: [
                ['arm', '1'],
                ['after', '1'],
            ],
        },
        {
            behavior: 'applies lastpipe assignments and the rightmost pipefail status',
            source: 'set -o pipefail; shopt -s lastpipe; saved=before; (exit 3) | (exit 7) | { saved=after; :; }; rec "$?" "$saved"; (exit 3) | (exit 5); rec "$?"; set +o pipefail; (exit 7) | true; rec "$?"',
            args: [['7', 'after'], ['5'], ['0']],
        },
        { behavior: 'stores printf output in a variable on success', source: 'if printf -v value -- "-%s" red blue; then rec "$value"; else rec unreachable; fi; unset value; rec "${value-gone}"', args: [['-red-blue'], ['gone']] },
        { behavior: 'reads raw fields from a numbered descriptor to the delimiter', source: String.raw`if IFS=, read -r -u 3 -d : name count 3<<<'pea\r,7,8:ignored' <<<wrong; then rec "$name" "$count"; else rec unreachable; fi`, args: [[String.raw`pea\r`, '7,8']] },
        {
            behavior: 'distinguishes an empty line from EOF and clears the variable for both',
            source: `value=stale; if read -r value < /dev/null; then rec unreachable; else rec "$?" "$value"; fi; value=stale; read -r value <<< ''; rec "$?" "$value"`,
            args: [
                ['1', ''],
                ['0', ''],
            ],
        },
        { behavior: 'continues in the parent after a nested shell exits', source: `/usr/bin/env child=yes /bin/sh -c 'rec "$child" "$1"; exit 3; rec unreachable' zero 'two words'; rec after`, args: [['yes', 'two words'], ['after']] },
        { behavior: 'appends through a duplicate after reopening the original descriptor', source: String.raw`printf 'rec seed\n' > saved.sh; printf 'rec appended\n' 3>>saved.sh >&3 3>unused.sh; /bin/sh saved.sh; /bin/sh unused.sh`, args: [['seed'], ['appended']], writes: true },
        { behavior: 'truncates the first file and writes to the last', source: String.raw`printf 'rec stale\n' > first.sh; printf 'rec final\n' > first.sh > last.sh; /bin/sh first.sh; /bin/sh last.sh`, args: [['final']], writes: true },
        { behavior: 'keeps printf assignment out of redirected stdout', source: String.raw`printf 'rec seed\n' > saved.sh; printf -v value '%s\n' 'rec leaked' >> saved.sh; rec "$value"; /bin/sh saved.sh`, args: [['rec leaked\n'], ['seed']], writes: true },
        { behavior: 'distinguishes numbered cat output from the original script', source: 'cat -n <<< "rec no" > numbered.sh; /bin/sh numbered.sh; rec end', args: [['end']], writes: true },
        { behavior: 'skips an unreachable recursive call in a newly written script', source: `printf '[ -e none ] && /bin/sh again.sh; rec once' > again.sh; /bin/sh again.sh`, args: [['once']], writes: true },
    ])(
        '$behavior',
        Effect.fnUntraced(function* ({ source, args, writes = false }) {
            const options = writes ? { cwd: yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()) } : {};
            const { calls, exit, records } = yield* analyzeBesideRun('bash', source, options);
            assert.strictEqual(exit, 0);
            assert.deepStrictEqual(records.map(Struct.get('args')), args);
            assert.deepStrictEqual(
                calls.map((call) => Option.getOrNull(call.args)),
                args,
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

    it.effect.each<{ readonly behavior: string; readonly source: string; readonly inputs: readonly (readonly [string, string | null])[] }>([
        {
            behavior: 'snapshots a descriptor at each duplication',
            source: 'rec early 3<<<old <&3 3<<<new; rec late 3<<<old 3<<<new <&3',
            inputs: [
                ['early', 'old\n'],
                ['late', 'new\n'],
            ],
        },
        {
            behavior: 'preserves a saved input after closing its original descriptor',
            source: 'rec saved 3<<<saved <&3 3<&-; rec closed 3<<<lost <&3 0<&-; rec empty < /dev/null',
            inputs: [
                ['saved', 'saved\n'],
                ['closed', null],
                ['empty', ''],
            ],
        },
        {
            behavior: 'inherits open descriptors and restores them after a function and a nested shell',
            source: `{ f() { rec function <&3; }; f 3<<<local; /bin/sh -c 'rec nested <&3' 3<<<child; rec restored <&3; } 3<<<outer`,
            inputs: [
                ['function', 'local\n'],
                ['nested', 'child\n'],
                ['restored', 'outer\n'],
            ],
        },
    ])(
        '$behavior',
        Effect.fnUntraced(function* ({ source, inputs }) {
            const { calls, exit, records } = yield* analyzeBesideRun('bash', source);
            assert.strictEqual(exit, 0);
            assert.deepStrictEqual(
                records.map(({ args, input }) => [args, input]),
                inputs.map(([arg, input]) => [[arg], input ?? '']),
            );
            assert.deepStrictEqual(
                calls.map(({ args, stdin }) => [Option.getOrNull(args), stdin]),
                inputs.map(([arg, input]): [string[], Invocation['stdin']] => [[arg], input === null ? { _tag: 'Closed' } : { _tag: 'Text', text: Option.some(input) }]),
            );
        }),
    );

    it.effect(
        'retains the pipe connection when a saved descriptor becomes stdin again',
        Effect.fnUntraced(function* () {
            const { invocations, calls, exit, records } = yield* analyzeBesideRun('bash', 'echo streamed | rec copied 3<&0 </dev/null <&3; echo bypassed | rec empty 3<&0 </dev/null');
            assert.strictEqual(exit, 0);
            const upstream = invocations.filter((invocation) => invocation.runs('echo'));
            assert.deepStrictEqual(
                records.map(({ args, input }) => [args, input]),
                [
                    [['copied'], 'streamed\n'],
                    [['empty'], ''],
                ],
            );
            assert.deepStrictEqual(
                calls.map((call) => [Option.getOrNull(call.args), call.stdin._tag, upstream.filter((source) => source.feeds(call)).map((source) => Option.getOrNull(source.args))]),
                [
                    [['copied'], 'Piped', [['streamed']]],
                    [['empty'], 'Text', []],
                ],
            );
        }),
    );

    // --- [DIALECTS]

    it.effect.each<{ readonly shell: string; readonly source: string; readonly startup?: string }>([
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
        ...['bash', 'zsh', 'dash'].map((shell) => ({ shell, source: 'x=0; f() { local x=1 y=$x; rec "$x" "$y"; x=2; }; f; export x=3 z=$x; rec "$x" "$z"; none=; x=4 $none; rec "$x"' })),
        ...['bash', 'zsh', 'dash'].map((shell) => ({ shell, source: 'f() { return 3; }; f; rec "$?"; for q in 1 2; do false; done || rec last; for q in 1; do false; continue; done && rec continued; i=0; while [ "$i" -lt 2 ]; do i=$((i+1)); false; done || rec looped; case a in a) false;; esac || rec chosen' })),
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
        { shell: 'bash', source: 'case .. in *.) rec dots;; esac; [ -e none ] && x=1; x=$(false) || rec yes' },
        { shell: 'bash', source: 'a=(p); : "${a[1]:=x}"; rec "${a[1]}" assigned; b=(p); ((b[0]=5)); rec "${b[0]}" arithmetic; c=(p); c[2]=z; rec "${c[1]-none}" sparse' },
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
        { source: 'x=1; rec "$x"; declare -n r=x; r=9; rec "$x"', args: [['1']] },
        { source: `x=1; eval "$(printf 'x=2')"; rec "$x"; rec end`, args: [['end']] },
    ])(
        'retains $args as the known arguments across indirect assignments in $source',
        Effect.fnUntraced(function* ({ source, args }) {
            const { calls, records, unmatched } = yield* analyzeBesideRun('bash', source);
            assert.deepStrictEqual(Array.getSomes(calls.map(Struct.get('args'))), args);
            assert.deepStrictEqual(Array.difference(args, records.map(Struct.get('args'))), []);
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

    it.effect(
        'identifies calls missing from the analysis',
        Effect.fnUntraced(function* () {
            const { invocations, records, unmatched } = yield* analyzeBesideRun('bash', 'rec first; rec second');
            const rows = records.map(({ cwd, program, args, input }) => [cwd, program, ...args, input]);
            assert.lengthOf(rows, 2);
            assert.deepStrictEqual(unmatched([]), rows);
            assert.deepStrictEqual(unmatched(invocations.slice(1)), rows.slice(0, 1));
        }),
    );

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
