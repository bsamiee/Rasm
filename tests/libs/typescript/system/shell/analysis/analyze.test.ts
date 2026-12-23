import { assert, layer } from '@effect/vitest';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, FileSystem, Layer, Match, Option, Path, Predicate, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { installedDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const printers = (origin: Extract<Invocation['words'][number]['field']['pieces'][number], { readonly _tag: 'Unknown' }>['origin']): readonly string[] =>
    Match.value(origin).pipe(
        Match.tag('Substitution', ({ programs }) => programs),
        Match.tag('Variable', ({ origins }) => [...origins].flatMap(printers)),
        Match.orElse(() => []),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const analyzeBesideRun = Effect.fnUntraced(function* (program: string, source: string, { startup, cwd }: { readonly startup?: string | undefined; readonly cwd?: string } = {}) {
    const [shell, realShell, { start }] = yield* Effect.all([Shell, RealShell, installedDialects.service]);
    const { dialect, environment } = yield* start(program, { startup });
    const script = yield* shell.read(source, { dialect, cwd: cwd ?? realShell.workspace });
    const [invocations, { exit, records }] = yield* Effect.all([script.invocations, realShell.run(script.argv(), environment, cwd ?? realShell.workspace)]);
    const leaves = invocations.flatMap(Struct.get('leaves'));
    assert.strictEqual(exit, 0);
    return { invocations, leaves, records, unmatched: (candidates = leaves, files: ReadonlyMap<string, string> = new Map()) => realShell.findUnmatched(records, { candidates, leaves, files }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(installedDialects.layer, { excludeTestServices: true })('analyze', (it) => {
    it.effect.each<{ readonly shell: string; readonly source: string | ((paths: { readonly file: string; readonly dir: string }) => string); readonly wrapper: string; readonly startup?: string; readonly printers?: readonly string[] }>([
        { shell: 'bash', source: 'x=/safe; y=/safe; for i in 1 2 3; do rec -rf "$y"; y=$x; x=/; done', wrapper: '' },
        { shell: 'zsh', source: 'x="a b"; rec $x', wrapper: '' },
        { shell: 'bash', source: `X=; rec \${X:-/safe}/y`, wrapper: '' },
        { shell: 'bash', source: 'f() { local v=in; rec "$1" "$v"; }; v=out; f a; rec "$v"', wrapper: '' },
        { shell: 'bash', source: 'cd /tmp && rec a; if false; then rec no; else rec yes; fi; case x in x) rec case;; *) rec other;; esac', wrapper: '' },
        { shell: 'bash', source: 'n=0; while [ "$n" != 3 ]; do rec "$n"; n=$((n+1)); done', wrapper: '' },
        { shell: 'bash', source: 'eval "rec ev"; rec $(rec inner) | rec piped', wrapper: '', printers: ['rec'] },
        { shell: 'zsh', source: 'echo 1 | read v; rec "$v"', wrapper: '' },
        { shell: 'zsh', startup: `alias ll='rec -l' quiet='rec q'; alias -g G=mid; alias -s txt=rec`, source: 'll a\nquiet G\nx.txt', wrapper: '' },
        { shell: 'zsh', startup: `alias rec='rec -x'`, source: 'rec a', wrapper: '' },
        { shell: 'bash', source: '/usr/bin/env X=1 rec env', wrapper: 'env' },
        { shell: 'bash', source: `/bin/sh -c 'rec nested; rec "two words"'`, wrapper: 'sh' },
        { shell: 'zsh', source: `ssh host 'rec remote'`, wrapper: 'ssh' },
        { shell: 'bash', source: `/bin/sh <<'EOF'\nrec heredoc\nEOF`, wrapper: 'sh' },
        { shell: 'bash', source: `/usr/bin/env /bin/sh -c 'rec deep'`, wrapper: 'sh' },
        { shell: 'bash', source: '/usr/bin/find . -maxdepth 0 -exec rec found {} +', wrapper: 'find' },
        { shell: 'bash', source: `x=1; export y=2; z=3 /bin/sh -c 'rec "$x" "$y" "$z" "$0" "$1"' zero one`, wrapper: 'sh' },
        { shell: 'zsh', source: `/bin/sh -c 'x="a b"; rec $x'`, wrapper: 'sh' },
        { shell: 'bash', source: ({ file }) => `/bin/sh ${file} one`, wrapper: 'sourced' },
        { shell: 'bash', source: ({ dir }) => `/bin/cat > ${dir}/w.sh <<'EOF'\nrec written "$1"\nEOF\n/bin/sh ${dir}/w.sh two`, wrapper: 'w.sh' },
        { shell: 'bash', source: ({ dir }) => `printf '%s %s\\n' rec printed > ${dir}/p.sh && /bin/sh ${dir}/p.sh`, wrapper: 'p.sh' },
        { shell: 'bash', source: ({ file }) => `f() { . ${file} one; rec "$v" "$1"; }; f a`, wrapper: '' },
        { shell: 'bash', source: 'echo p | { rec sorted | rec head; } | rec count', wrapper: '' },
        { shell: 'bash', source: ({ file }) => `rec h <<'EOF'\nhd\nEOF\nrec f < ${file}; rec n < /dev/null; { rec g; } < ${file}; while rec w; do break; done <<< 'ws'; rec bg & wait`, wrapper: '' },
        { shell: 'bash', source: 'T=$(rec made); for d in "$T"; do f() { local u="$1"; export E="$u"; rec "$u" "$E"; }; f "$d"; done', wrapper: '', printers: ['rec'] },
        { shell: 'bash', source: ({ file }) => `f() { rec fn; }; f <<< 'fs'; rec $(rec sub) <<< 'x'; if rec c <<< 'ci'; then rec t; fi < ${file}; case a in a) rec arm;; esac <<< 'ca'; /bin/sh -c 'rec inner' <<< 'ns'`, wrapper: '', printers: ['rec'] },
        { shell: 'bash', source: 'if [ -e a.txt ]; then x=a; else x=b; fi; export y=$x; case $x in a) rec A "$y";; b) rec B "$y";; esac', wrapper: '' },
        { shell: 'bash', source: 'if [ -e none ]; then x=a; else x=b; fi; export y=$x; case $x in a) rec A "$y";; b) rec B "$y";; esac', wrapper: '' },
        { shell: 'bash', source: 'f() { export X=in; local L=in; }; L=out; f; rec "$X" "$L"', wrapper: '' },
    ])(
        '$shell analyzes $source so every real execution fits an invocation inside "$wrapper"',
        Effect.fnUntraced(function* ({ shell, source, wrapper, startup, printers: expected = [] }) {
            const [realShell, path] = yield* Effect.all([RealShell, Path.Path]);
            const body = 'v=sourced\nrec file "$1" "$0"\n';
            const file = yield* realShell.write('sourced', body);
            const { invocations, leaves, records, unmatched } = yield* analyzeBesideRun(shell, Predicate.isFunction(source) ? source({ file, dir: path.dirname(file) }) : source, { startup });
            const candidates = leaves.filter(({ within: [closest] }) => wrapper === '' || (closest?._tag === 'Wrapper' && closest.name === wrapper) || (closest?._tag === 'File' && closest.path.endsWith(`/${wrapper}`)));
            const printed = Array.dedupe(candidates.flatMap(({ words }) => words.flatMap(({ field }) => field.pieces.flatMap((piece) => (piece._tag === 'Unknown' ? printers(piece.origin) : [])))));
            assert.isNotEmpty(records);
            assert.deepStrictEqual(unmatched(candidates, new Map([[file, body]])), []);
            assert.isFalse(invocations.some(({ opaque, program }) => opaque && program._tag === 'External' && program.name === wrapper));
            assert.deepStrictEqual(printed, expected);
        }),
    );

    it.effect.each([
        { shell: 'bash', source: 'until true; do rec unreachable; done; rec finished', calls: [['finished']], forbidden: ['unreachable'] },
        {
            shell: 'bash',
            source: 'for ((i=0; i<2; i++)); do rec loop "$i"; done',
            calls: [
                ['loop', '0'],
                ['loop', '1'],
            ],
            forbidden: [],
        },
        { shell: 'zsh', source: 'repeat 2 do rec repeated; done', calls: [['repeated'], ['repeated']], forbidden: [] },
        { shell: 'bash', source: 'case a in a) rec first ;& b) rec second ;; esac', calls: [['first'], ['second']], forbidden: [] },
        { shell: 'bash', source: 'case a in a) rec first ;;& b) rec unreachable ;; a) rec matched ;; esac', calls: [['first'], ['matched']], forbidden: ['unreachable'] },
        { shell: 'zsh', source: '{ rec tried; } always { rec cleanup; }', calls: [['tried'], ['cleanup']], forbidden: [] },
        { shell: 'bash', source: 'coproc rec worker < /dev/null; wait', calls: [['worker']], forbidden: [] },
        { shell: 'bash', source: 'for n in first second; do rec "$n"; break; rec unreachable; done; rec done', calls: [['first'], ['done']], forbidden: ['unreachable', 'second'] },
        { shell: 'bash', source: 'for n in first second; do rec "$n"; continue; rec unreachable; done; rec done', calls: [['first'], ['second'], ['done']], forbidden: ['unreachable'] },
        { shell: 'bash', source: 'f() { rec inside; return; rec unreachable; }; f; rec outside', calls: [['inside'], ['outside']], forbidden: ['unreachable'] },
        { shell: 'bash', source: 'rec before; exit; rec unreachable', calls: [['before']], forbidden: ['unreachable'] },
        { shell: 'bash', source: 'set -- red green blue; shift 2; rec "$@"', calls: [['blue']], forbidden: [] },
        { shell: 'bash', startup: 'set -o pipefail', source: 'false | true || rec recovered', calls: [['recovered']], forbidden: [] },
        { shell: 'bash', source: 'false | true || rec unreachable; rec after', calls: [['after']], forbidden: ['unreachable'] },
    ])(
        '$shell analyzes $source without its unreachable commands',
        Effect.fnUntraced(function* ({ shell, startup, source, calls, forbidden }) {
            const { leaves, records, unmatched } = yield* analyzeBesideRun(shell, source, { startup });
            assert.deepStrictEqual(records.map(Struct.get('args')), calls);
            assert.deepStrictEqual(unmatched(), []);
            assert.deepStrictEqual(
                Array.intersection(
                    leaves.filter((invocation) => invocation.runs('rec')).flatMap((invocation) => Option.toArray(invocation.operand())),
                    forbidden,
                ),
                [],
            );
        }),
    );

    it.effect(
        'marks coprocesses and asynchronous commands as background',
        Effect.fnUntraced(function* () {
            const { leaves } = yield* analyzeBesideRun('bash', 'coproc rec worker < /dev/null; rec async & wait; rec fg');
            assert.deepStrictEqual(
                leaves.filter((invocation) => invocation.runs('rec')).map((invocation) => [invocation.operand(), invocation.background]),
                [
                    [Option.some('worker'), true],
                    [Option.some('async'), true],
                    [Option.some('fg'), false],
                ],
            );
        }),
    );

    it.effect(
        'ends a recursive function call at one unknown recursion',
        Effect.fnUntraced(function* () {
            const { leaves, records, unmatched } = yield* analyzeBesideRun('bash', 'f() { rec step; if [ "$1" = one ]; then f two; fi; }; f one');
            assert.deepStrictEqual(records.map(Struct.get('args')), [['step'], ['step']]);
            assert.deepStrictEqual(unmatched(), []);
            assert.deepStrictEqual(
                leaves.flatMap(({ program }) => (program._tag === 'Unknown' ? [program.origin._tag] : [])),
                ['Recursion'],
            );
        }),
    );

    it.effect(
        'follows pushd into a known directory and leaves the directory after popd unknown',
        Effect.fnUntraced(function* () {
            const [realShell, path, fs] = yield* Effect.all([RealShell, Path.Path, FileSystem.FileSystem]);
            const cwd = yield* fs.realPath(realShell.workspace);
            const { leaves, records } = yield* analyzeBesideRun('bash', 'pushd dir; rec inside; popd; rec outside', { cwd });
            const directory = path.join(cwd, 'dir');
            assert.deepStrictEqual(records.map(Struct.get('cwd')), [directory, cwd]);
            assert.deepStrictEqual(leaves.filter((invocation) => invocation.runs('rec')).map(Struct.get('cwd')), [Option.some(directory), Option.none()]);
        }),
    );

    it.layer(
        Layer.effect(
            Shell,
            Shell.make({
                processor,
                programs: [
                    {
                        name: 'rec',
                        flags: [
                            ['none', '-r'],
                            ['one', '-o', '--out'],
                        ],
                        values: { '-o': { roles: ['write'] } },
                        operands: [{ roles: ['delete'], count: 'rest', tree: true }],
                        abbreviates: true,
                    },
                ],
            }),
        ),
    )('with a caller row', (extended) => {
        extended.effect.each([
            { shell: 'bash', source: 'cd dir && rec -r -o out --out=o2 -- a -b < ../a.txt > log', args: ['-r', '-o', 'out', '--out=o2', '--', 'a', '-b'], deletes: ['a', '-b'], writes: ['out', 'o2', 'log'], reads: ['../a.txt'], opaque: false },
            { shell: 'zsh', source: 'f=c.txt; rec -ro"$f" --o=o2 x y', args: ['-roc.txt', '--o=o2', 'x', 'y'], deletes: ['x', 'y'], writes: ['c.txt', 'o2'], reads: [], opaque: false },
            { shell: 'bash', source: 'rec --unknown z -r w >> log', args: ['--unknown', 'z', '-r', 'w'], deletes: ['z', 'w'], writes: ['log'], reads: [], opaque: true },
        ])(
            '$shell binds $source to the paths the real program receives',
            Effect.fnUntraced(function* ({ shell, source, args, deletes, writes, reads, opaque }) {
                const path = yield* Path.Path;
                const { leaves, records, unmatched } = yield* analyzeBesideRun(shell, source);
                const resolve = (names: readonly string[]) => records.flatMap(({ cwd }) => names.map((name) => path.resolve(cwd, name)));
                const texts = (fields: Invocation['reads']) => fields.flatMap(({ text }) => Option.toArray(text));
                assert.deepStrictEqual(records.map(Struct.get('args')), [args]);
                assert.deepStrictEqual(unmatched(), []);
                assert.deepStrictEqual(
                    leaves.filter((invocation) => invocation.runs('rec')).map((invocation) => ({ deletes: texts(invocation.arguments.effects.deletes), writes: texts(invocation.writes), reads: texts(invocation.reads), recursive: invocation.has('-r'), opaque: invocation.opaque })),
                    [{ deletes: resolve(deletes), writes: resolve(writes), reads: resolve(reads), recursive: true, opaque }],
                );
            }),
        );
    });
});
