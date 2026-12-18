import { assert, layer } from '@effect/vitest';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, FileSystem, Layer, Match, Option, Path, Predicate, Result, Struct, UndefinedOr } from 'effect';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCED = 'v=sourced\nrec file "$1" "$0"\n';

// --- [OPERATIONS] ----------------------------------------------------------------------

const printers = (origin: Extract<Invocation['words'][number]['field']['pieces'][number], { readonly _tag: 'Unknown' }>['origin']): readonly string[] =>
    Match.value(origin).pipe(
        Match.tag('Substitution', ({ programs }) => programs),
        Match.tag('Variable', ({ origins }) => [...origins].flatMap(printers)),
        Match.orElse(() => []),
    );

const knownPaths = (fields: Invocation['reads']) => Array.filterMap(fields, ({ text }) => (Option.isSome(text) && !text.value.endsWith('/**') ? Result.succeed(text.value) : Result.failVoid));

const customRec = Layer.effect(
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

layer(Layer.effectContext(InstalledDialects.open), { excludeTestServices: true })('analyze', (it) => {
    it.effect.each<{ readonly shell: 'bash' | 'zsh'; readonly source: string | ((paths: { readonly file: string; readonly dir: string }) => string); readonly wrapper: string; readonly startup?: string; readonly printers?: readonly string[] }>([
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
        { shell: 'bash', source: ({ file }) => `/bin/sh ${file} one`, wrapper: 'startup' },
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
        '$shell analyzes $source so every real execution fits an invocation with matching stdin, wrapper "$wrapper", and printers',
        Effect.fnUntraced(function* ({ shell: kind, source, wrapper, startup, printers: expectedPrinters = [] }) {
            const [shell, realShell, { named, probe }, path] = yield* Effect.all([Shell, RealShell, InstalledDialects, Path.Path]);
            const environment = yield* UndefinedOr.match(startup, { onUndefined: () => Effect.succeed({}), onDefined: (lines) => Effect.map(realShell.writeZshenv(lines), (ZDOTDIR) => ({ ZDOTDIR })) });
            const file = yield* realShell.writeStartup(SOURCED);
            const text = Predicate.isFunction(source) ? source({ file, dir: path.dirname(file) }) : source;
            const dialect = startup === undefined ? named[kind] : yield* probe(kind, environment);
            const script = yield* shell.read(text, { dialect, cwd: realShell.workspace });
            const [invocations, { records }] = yield* Effect.all([script.invocations, realShell.run(script.argv(), environment, realShell.workspace)]);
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
                    realShell.findUnmatched(records, { candidates, leaves, files: new Map([[file, SOURCED]]) }),
                    invocations.some(({ opaque, program }) => opaque && program._tag === 'External' && program.name === wrapper),
                    printed,
                    new Set(records.map(({ program }) => program)).isSupersetOf(new Set(printed)),
                ],
                [true, [], false, expectedPrinters, true],
            );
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
    ] satisfies readonly { readonly shell: 'bash' | 'zsh'; readonly source: string; readonly calls: readonly (readonly string[])[]; readonly forbidden: readonly string[] }[])(
        '$shell analyzes control flow in $source and excludes unreachable commands',
        Effect.fnUntraced(function* ({ shell: kind, source, calls, forbidden }) {
            const [shell, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const script = yield* shell.read(source, { dialect: named[kind], cwd: realShell.workspace });
            const [invocations, { records }] = yield* Effect.all([script.invocations, realShell.run(script.argv(), {}, realShell.workspace)]);
            const leaves = invocations.flatMap(Struct.get('leaves'));
            assert.deepStrictEqual<unknown>(
                records.map(({ args }) => args),
                calls,
            );
            assert.deepStrictEqual(realShell.findUnmatched(records, { candidates: leaves, leaves, files: new Map() }), []);
            assert.deepStrictEqual(
                Array.filterMap(leaves, (invocation) => {
                    const word = invocation.runs('rec') ? invocation.operand() : Option.none();
                    return Option.isSome(word) && forbidden.some((operand) => operand === word.value) ? Result.succeed(word.value) : Result.failVoid;
                }),
                [],
            );
        }),
    );

    it.effect(
        'marks coprocess and asynchronous commands as background and foreground commands as not background',
        Effect.fnUntraced(function* () {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const script = yield* shell.read('coproc rec worker < /dev/null; rec async & wait; rec fg', { dialect: named.bash });
            const byOperand = new Map((yield* script.invocations).flatMap((invocation) => (invocation.runs('rec') ? Option.toArray(invocation.operand()).map((label) => [label, invocation.background] as const) : [])));
            assert.isTrue(byOperand.get('worker'));
            assert.isTrue(byOperand.get('async'));
            assert.isFalse(byOperand.get('fg'));
        }),
    );

    it.effect(
        'records a recursive function call as an unknown recursion without descending indefinitely',
        Effect.fnUntraced(function* () {
            const [shell, { named }, realShell] = yield* Effect.all([Shell, InstalledDialects, RealShell]);
            const script = yield* shell.read('f() { rec step; if [ "$1" = one ]; then f two; fi; }; f one', { dialect: named.bash, cwd: realShell.workspace });
            const [invocations, { records }] = yield* Effect.all([script.invocations, realShell.run(script.argv(), {}, realShell.workspace)]);
            const leaves = invocations.flatMap(Struct.get('leaves'));
            assert.deepStrictEqual(
                records.map(({ args }) => args),
                [['step'], ['step']],
            );
            assert.deepStrictEqual(realShell.findUnmatched(records, { candidates: leaves, leaves, files: new Map() }), []);
            assert.deepStrictEqual(
                leaves.flatMap(({ program }) => (program._tag === 'Unknown' ? [program.origin._tag] : [])),
                ['Recursion'],
            );
        }),
    );

    it.effect.each([
        { pipefail: true, startup: 'set -o pipefail', source: 'set -o pipefail; false | true || rec recovered', calls: [['recovered']], reached: true },
        { pipefail: false, startup: 'set +o pipefail', source: 'false | true || rec unreachable', calls: [], reached: false },
    ] as const)(
        'handles pipeline failure branch when pipefail=$pipefail matching real bash',
        Effect.fnUntraced(function* ({ pipefail, startup, source, calls, reached }) {
            const [shell, realShell, { probe }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const dialect = yield* probe('bash', {}, yield* realShell.writeStartup(startup));
            const script = yield* shell.read(source, { dialect, cwd: realShell.workspace });
            const [invocations, { records }] = yield* Effect.all([script.invocations, realShell.run(script.argv(), {}, realShell.workspace)]);
            const leaves = invocations.flatMap(Struct.get('leaves'));
            assert.strictEqual(dialect.options.pipefail, pipefail);
            assert.deepStrictEqual<unknown>(
                records.map(({ args }) => args),
                calls,
            );
            assert.strictEqual(
                leaves.some((invocation) => invocation.runs('rec')),
                reached,
            );
            assert.deepStrictEqual(realShell.findUnmatched(records, { candidates: leaves, leaves, files: new Map() }), []);
        }),
    );

    it.effect(
        'pushd enters a known directory while popd leaves a conservative working directory',
        Effect.fnUntraced(function* () {
            const [shell, { named }, realShell, path, fs] = yield* Effect.all([Shell, InstalledDialects, RealShell, Path.Path, FileSystem.FileSystem]);
            const root = yield* fs.realPath(realShell.workspace);
            const script = yield* shell.read('pushd dir; rec inside; popd; rec outside', { dialect: named.bash, cwd: root });
            const [invocations, { records }] = yield* Effect.all([script.invocations, realShell.run(script.argv(), {}, root)]);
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

    it.layer(customRec)('caller flags and paths', (roles) => {
        roles.effect.each([
            { shell: 'bash', source: 'cd dir && rec -r -o out --out=o2 -- a -b < ../a.txt > log', args: ['-r', '-o', 'out', '--out=o2', '--', 'a', '-b'], deletes: ['a', '-b'], writes: ['out', 'o2', 'log'], reads: ['../a.txt'], opaque: false },
            { shell: 'zsh', source: 'f=c.txt; rec -ro"$f" --o=o2 x y', args: ['-roc.txt', '--o=o2', 'x', 'y'], deletes: ['x', 'y'], writes: ['c.txt', 'o2'], reads: [], opaque: false },
            { shell: 'bash', source: 'rec --unknown z -r w >> log', args: ['--unknown', 'z', '-r', 'w'], deletes: ['z', 'w'], writes: ['log'], reads: [], opaque: true },
        ] as const)(
            '$shell binds $source against a caller row to the flags, operands, and paths the real program receives',
            Effect.fnUntraced(function* ({ shell: kind, source, args, deletes, writes, reads, opaque }) {
                const [shell, realShell, { named }, path] = yield* Effect.all([Shell, RealShell, InstalledDialects, Path.Path]);
                const script = yield* shell.read(source, { dialect: named[kind], cwd: realShell.workspace });
                const [invocations, { records }] = yield* Effect.all([script.invocations, realShell.run(script.argv(), {}, realShell.workspace)]);
                const record = Option.getOrThrow(Array.head(records));
                const leaves = invocations.flatMap(Struct.get('leaves'));
                const found = Option.getOrThrow(Array.findFirst(leaves, (invocation) => invocation.program._tag === 'External' && invocation.program.name === 'rec'));
                const resolved = (names: readonly string[]) => names.map((name) => path.resolve(record.cwd, name));
                assert.deepStrictEqual<unknown>(
                    records.map(({ args: recorded }) => recorded),
                    [args],
                );
                assert.deepStrictEqual(realShell.findUnmatched(records, { candidates: [found], leaves, files: new Map() }), []);
                assert.deepStrictEqual<unknown>(
                    { deletes: knownPaths(found.arguments.effects.deletes), writes: knownPaths(found.writes), reads: knownPaths(found.reads), bound: found.has('-r'), opaque: found.opaque },
                    { deletes: resolved(deletes), writes: resolved(writes), reads: resolved(reads), bound: true, opaque },
                );
            }),
        );
    });
});
