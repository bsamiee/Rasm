import { assert, it } from '@effect/vitest';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, FileSystem, Layer, Match, Option, Path, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { Dialects } from '#/dialects';
import { Oracle } from '#/oracle';

// --- [OPERATIONS] ----------------------------------------------------------------------

const printers = (origin: Extract<Invocation['words'][number]['field']['pieces'][number], { readonly _tag: 'Unknown' }>['origin']): readonly string[] =>
    Match.value(origin).pipe(
        Match.tag('Substitution', ({ programs }) => programs),
        Match.tag('Variable', ({ origins }) => [...origins].flatMap(printers)),
        Match.orElse(() => []),
    );
const known = (fields: Invocation['reads']) => Array.getSomes(fields.map(Struct.get('text'))).filter((text) => !text.endsWith('/**'));
const sourced = 'v=sourced\nrec file "$1" "$0"\n';
const rec = Layer.effect(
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
);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Dialects.layer, { excludeTestServices: true })('walk', (suite) => {
    suite.effect.each([
        { shell: 'bash', source: 'x=/safe; y=/safe; for i in 1 2 3; do rec -rf "$y"; y=$x; x=/; done', wrapper: '' },
        { shell: 'zsh', source: 'x="a b"; rec $x', wrapper: '' },
        { shell: 'bash', source: `X=; rec \${X:-/safe}/y`, wrapper: '' },
        { shell: 'bash', source: 'f() { local v=in; rec "$1" "$v"; }; v=out; f a; rec "$v"', wrapper: '' },
        { shell: 'bash', source: 'cd /tmp && rec a; if false; then rec no; else rec yes; fi; case x in x) rec case;; *) rec other;; esac', wrapper: '' },
        { shell: 'bash', source: 'n=0; while [ "$n" != 3 ]; do rec "$n"; n=$((n+1)); done', wrapper: '' },
        { shell: 'bash', source: 'eval "rec ev"; rec $(rec inner) | rec piped', wrapper: '', printers: ['rec'] },
        { shell: 'zsh', source: 'echo 1 | read v; rec "$v"', wrapper: '' },
        { shell: 'aliased', source: 'll a\nquiet G\nx.txt', wrapper: '' },
        { shell: 'bash', source: '/usr/bin/env X=1 rec env', wrapper: 'env' },
        { shell: 'bash', source: '/usr/bin/timeout 5 rec timed', wrapper: 'timeout' },
        { shell: 'bash', source: '/usr/bin/nohup rec hup', wrapper: 'nohup' },
        { shell: 'bash', source: `/bin/sh -c 'rec nested; rec "two words"'`, wrapper: 'sh' },
        { shell: 'zsh', source: `ssh host 'rec remote'`, wrapper: 'ssh' },
        { shell: 'bash', source: `/bin/sh <<'EOF'\nrec heredoc\nEOF`, wrapper: 'sh' },
        { shell: 'bash', source: `/usr/bin/env /bin/sh -c 'rec deep'`, wrapper: 'sh' },
        { shell: 'bash', source: '/usr/bin/find . -maxdepth 0 -exec rec found {} +', wrapper: 'find' },
        { shell: 'bash', source: `x=1; export y=2; z=3 /bin/sh -c 'rec "$x" "$y" "$z" "$0" "$1"' zero one`, wrapper: 'sh' },
        { shell: 'zsh', source: `/bin/sh -c 'x="a b"; rec $x'`, wrapper: 'sh' },
        { shell: 'bash', source: '/bin/sh {file} one', wrapper: 'startup' },
        { shell: 'bash', source: `/bin/cat > {dir}/w.sh <<'EOF'\nrec written "$1"\nEOF\n/bin/sh {dir}/w.sh two`, wrapper: 'w.sh' },
        { shell: 'bash', source: 'f() { . {file} one; rec "$v" "$1"; }; f a', wrapper: '' },
        { shell: 'bash', source: 'echo p | { rec sorted | rec head; } | rec count', wrapper: '' },
        { shell: 'bash', source: `rec h <<'EOF'\nhd\nEOF\nrec f < {file}; rec n < /dev/null; { rec g; } < {file}; while rec w; do break; done <<< 'ws'; rec bg & wait`, wrapper: '' },
        { shell: 'bash', source: 'T=$(rec made); for d in "$T"; do f() { local u="$1"; export E="$u"; rec "$u" "$E"; }; f "$d"; done', wrapper: '', printers: ['rec'] },
        { shell: 'bash', source: `f() { rec fn; }; f <<< 'fs'; rec $(rec sub) <<< 'x'; if rec c <<< 'ci'; then rec t; fi < {file}; case a in a) rec arm;; esac <<< 'ca'; /bin/sh -c 'rec inner' <<< 'ns'`, wrapper: '', printers: ['rec'] },
        { shell: 'bash', source: 'if [ -e a.txt ]; then x=a; else x=b; fi; export y=$x; case $x in a) rec A "$y";; b) rec B "$y";; esac', wrapper: '' },
        { shell: 'bash', source: 'if [ -e none ]; then x=a; else x=b; fi; export y=$x; case $x in a) rec A "$y";; b) rec B "$y";; esac', wrapper: '' },
        { shell: 'bash', source: 'f() { export X=in; local L=in; }; L=out; f; rec "$X" "$L"', wrapper: '' },
    ] as const)(
        '$shell walks $source to invocations every recorded real command fits with the standard input it read, each inner one under wrapper or file "$wrapper", its unknown words naming the recorded programs $printers that printed them',
        Effect.fnUntraced(function* ({ shell: kind, source, wrapper, ...row }) {
            const [shell, oracle, { named, probed }, path] = yield* Effect.all([Shell, Oracle, Dialects, Path.Path]);
            const environment = kind === 'aliased' ? { ZDOTDIR: yield* oracle.zshenv(`alias ll='rec -l' quiet='rec q'; alias -g G=mid; alias -s txt=rec`) } : {};
            const file = yield* oracle.written(sourced);
            const script = yield* shell.read(source.replaceAll('{file}', file).replaceAll('{dir}', path.dirname(file)), { dialect: kind === 'aliased' ? yield* probed('zsh', environment) : named[kind], cwd: oracle.fixture });
            const [invocations, { records }] = yield* Effect.all([script.invocations, oracle.run(script.argv(), environment, oracle.fixture)]);
            const leaves = invocations.flatMap(Struct.get('leaves'));
            const candidates = leaves.filter(({ within: [closest] }) => wrapper === '' || (closest?._tag === 'Wrapper' && closest.name === wrapper) || (closest?._tag === 'File' && closest.path.endsWith(`/${wrapper}`)));
            const printed = Array.dedupe(
                candidates
                    .flatMap(({ words }) => words)
                    .flatMap(({ field }) => field.pieces)
                    .flatMap((piece) => (piece._tag === 'Unknown' ? printers(piece.origin) : [])),
            );
            assert.deepStrictEqual<unknown>(
                [
                    records.length > 0,
                    oracle.unmatched(records, { candidates, leaves, files: new Map([[file, sourced]]) }),
                    invocations.some(({ opaque, program }) => opaque && program._tag === 'External' && program.name === wrapper),
                    printed,
                    new Set(records.map(({ program }) => program)).isSupersetOf(new Set(printed)),
                ],
                [true, [], false, 'printers' in row ? row.printers : [], true],
            );
        }),
    );

    suite.effect.each([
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
    ] satisfies readonly { readonly shell: 'bash' | 'zsh'; readonly source: string; readonly calls: readonly (readonly string[])[]; readonly forbidden: readonly string[] }[])(
        '$shell walks control flow in $source and excludes commands whose transfer cannot be reached',
        Effect.fnUntraced(function* ({ shell: kind, source, calls, forbidden }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const script = yield* shell.read(source, { dialect: named[kind], cwd: oracle.fixture });
            const [invocations, { records }] = yield* Effect.all([script.invocations, oracle.run(script.argv(), {}, oracle.fixture)]);
            const leaves = invocations.flatMap(Struct.get('leaves'));
            assert.deepStrictEqual<unknown>(
                records.map(({ args }) => args),
                calls,
            );
            assert.deepStrictEqual(oracle.unmatched(records, { candidates: leaves, leaves, files: new Map() }), []);
            assert.deepStrictEqual(
                Array.getSomes(leaves.filter((invocation) => invocation.runs('rec')).map((invocation) => invocation.operand())).filter((word) => forbidden.some((operand) => operand === word)),
                [],
            );
        }),
    );

    suite.effect(
        'marks coprocess execution as background',
        Effect.fnUntraced(function* () {
            const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
            const script = yield* shell.read('coproc rec worker < /dev/null; wait', { dialect: named.bash });
            const invocations = yield* script.invocations;
            const worker = Option.getOrThrow(Array.findFirst(invocations, (invocation) => invocation.runs('rec')));
            assert.isTrue(worker.background);
        }),
    );

    suite.effect(
        'records a recursive function call as an unknown recursion without descending indefinitely',
        Effect.fnUntraced(function* () {
            const [shell, { named }, oracle] = yield* Effect.all([Shell, Dialects, Oracle]);
            const script = yield* shell.read('f() { rec step; if [ "$1" = one ]; then f two; fi; }; f one', { dialect: named.bash, cwd: oracle.fixture });
            const [invocations, { records }] = yield* Effect.all([script.invocations, oracle.run(script.argv(), {}, oracle.fixture)]);
            const leaves = invocations.flatMap(Struct.get('leaves'));
            assert.deepStrictEqual(
                records.map(({ args }) => args),
                [['step'], ['step']],
            );
            assert.deepStrictEqual(oracle.unmatched(records, { candidates: leaves, leaves, files: new Map() }), []);
            assert.deepStrictEqual(
                leaves.flatMap(({ program }) => (program._tag === 'Unknown' ? [program.origin._tag] : [])),
                ['Recursion'],
            );
        }),
    );

    suite.effect(
        'reaches the failure arm of a pipeline under a dialect with pipefail enabled',
        Effect.fnUntraced(function* () {
            const [shell, oracle, { probed }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const startup = yield* oracle.written('set -o pipefail');
            const dialect = yield* probed('bash', {}, startup);
            const script = yield* shell.read('set -o pipefail; false | true || rec recovered', { dialect, cwd: oracle.fixture });
            const [invocations, { records }] = yield* Effect.all([script.invocations, oracle.run(script.argv(), {}, oracle.fixture)]);
            const leaves = invocations.flatMap(Struct.get('leaves'));
            assert.isTrue(dialect.options.pipefail);
            assert.deepStrictEqual(
                records.map(({ args }) => args),
                [['recovered']],
            );
            assert.deepStrictEqual(oracle.unmatched(records, { candidates: leaves, leaves, files: new Map() }), []);
        }),
    );

    suite.effect(
        'pushd enters a known directory while popd leaves a conservative working directory',
        Effect.fnUntraced(function* () {
            const [shell, { named }, oracle, path, fs] = yield* Effect.all([Shell, Dialects, Oracle, Path.Path, FileSystem.FileSystem]);
            const root = yield* fs.realPath(oracle.fixture);
            const script = yield* shell.read('pushd dir; rec inside; popd; rec outside', { dialect: named.bash, cwd: root });
            const [invocations, { records }] = yield* Effect.all([script.invocations, oracle.run(script.argv(), {}, root)]);
            const recs = invocations.filter((invocation) => invocation.runs('rec'));
            assert.deepStrictEqual(
                records.map(({ args, cwd }) => [args, cwd]),
                [
                    [['inside'], path.join(root, 'dir')],
                    [['outside'], root],
                ],
            );
            assert.deepStrictEqual(
                recs.map((invocation) => [invocation.operand(), invocation.cwd]),
                [
                    [Option.some('inside'), Option.some(path.join(root, 'dir'))],
                    [Option.some('outside'), Option.none()],
                ],
            );
        }),
    );

    suite.layer(rec)('caller flags and paths', (roles) => {
        roles.effect.each([
            { shell: 'bash', source: 'cd dir && rec -r -o out --out=o2 -- a -b < ../a.txt > log', args: ['-r', '-o', 'out', '--out=o2', '--', 'a', '-b'], deletes: ['a', '-b'], writes: ['out', 'o2', 'log'], reads: ['../a.txt'], opaque: false },
            { shell: 'bash', source: 'cd dir; rec -r -o out a > log', args: ['-r', '-o', 'out', 'a'], deletes: ['a'], writes: ['out', 'log'], reads: [], opaque: false },
            { shell: 'zsh', source: 'f=c.txt; rec -ro"$f" --o=o2 x y', args: ['-roc.txt', '--o=o2', 'x', 'y'], deletes: ['x', 'y'], writes: ['c.txt', 'o2'], reads: [], opaque: false },
            { shell: 'bash', source: 'rec --unknown z -r w >> log', args: ['--unknown', 'z', '-r', 'w'], deletes: ['z', 'w'], writes: ['log'], reads: [], opaque: true },
        ] as const)(
            '$shell binds $source against a caller row to the flags, operands, and paths the real program received',
            Effect.fnUntraced(function* ({ shell: kind, source, args, deletes, writes, reads, opaque }) {
                const [shell, oracle, { named }, path] = yield* Effect.all([Shell, Oracle, Dialects, Path.Path]);
                const script = yield* shell.read(source, { dialect: named[kind], cwd: oracle.fixture });
                const [invocations, { records }] = yield* Effect.all([script.invocations, oracle.run(script.argv(), {}, oracle.fixture)]);
                const record = Option.getOrThrow(Array.head(records));
                const leaves = invocations.flatMap(Struct.get('leaves'));
                const found = Option.getOrThrow(Array.findFirst(leaves, (invocation) => invocation.program._tag === 'External' && invocation.program.name === 'rec'));
                const resolved = (names: readonly string[]) => names.map((name) => path.resolve(record.cwd, name));
                assert.deepStrictEqual<unknown>(
                    records.map(({ args: recorded }) => recorded),
                    [args],
                );
                assert.deepStrictEqual(oracle.unmatched(records, { candidates: [found], leaves, files: new Map() }), []);
                assert.deepStrictEqual<unknown>({ deletes: known(found.deletes), writes: known(found.writes), reads: known(found.reads), bound: found.has('-r'), opaque: found.opaque }, { deletes: resolved(deletes), writes: resolved(writes), reads: resolved(reads), bound: true, opaque });
            }),
        );
    });
});
