import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, Option, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { assert, describe, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const ENVIRONMENT = { HOME: '/Users/bench', PATH: '/usr/bin:/bin', WORKSPACE: '/workspace/demo' };

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/shell', () => {
    it.for([
        { name: 'POSIX', speaks: 'sh', expandsBraces: false, tail: '"${artifact##*/}"' },
        { name: 'Zsh', speaks: 'zsh', expandsBraces: true, tail: '"${artifact:t}"' },
    ] as const)('$name parse, command resolution, and word expansion', ({ name, speaks, expandsBraces, tail }, { bench }) =>
        Effect.gen(function* () {
            const { parse } = yield* Shell.make({ processor });
            const run = Effect.runPromiseWith(yield* Effect.context());
            const dialect = Dialect.of(speaks, { binary: `/bin/${speaks}`, environment: ENVIRONMENT });
            const format = String.raw`%s:%s\n`;
            const components = (count: number) => Array.makeBy(count, (index) => ({ project: `component-${index}`, groups: index + 10, extra: index * 3, index }));
            const scripts = [2, 20].map((count) => {
                const blocks = components(count).map(({ project, groups, extra }) => {
                    const artifact = `${ENVIRONMENT.WORKSPACE}/${project}`;
                    return {
                        lines: [`project="${project}"`, 'artifact="${WORKSPACE}/${project}"', `count=$((${groups} + ${extra}))`, 'cp -R "${artifact}/src" "${artifact}/${MODE:-release}"', `printf '${format}' ${tail} "$count"`],
                        argv: [
                            ['cp', '-R', `${artifact}/src`, `${artifact}/release`],
                            ['printf', format, project, `${groups + extra}`],
                        ],
                    };
                });
                const lines = blocks.flatMap(Struct.get('lines'));
                return [lines.length, { source: lines.join('\n'), argv: blocks.flatMap(Struct.get('argv')) }] as const;
            });
            const words = yield* Effect.forEach([5, 50], (count) => {
                const written = components(count).flatMap(({ project, groups, index }) => {
                    const brace = `{src,test}/${project}`;
                    return [
                        { word: brace, fields: expandsBraces ? [`src/${project}`, `test/${project}`] : [brace] },
                        { word: `"\${WORKSPACE}/${project}/\${MODE:-release}"`, fields: [`${ENVIRONMENT.WORKSPACE}/${project}/release`] },
                        { word: `~/cache/${project}`, fields: [`${ENVIRONMENT.HOME}/cache/${project}`] },
                        { word: `"$((${index} + 10))"`, fields: [`${groups}`] },
                    ];
                });
                return Effect.map(parse(`printf '%s\\n' ${written.map(Struct.get('word')).join(' ')}`, { dialect }), (script) => [written.length, { script, words: script.tree.nodes('CallExpr').flatMap(({ args }) => args.slice(2)), fields: written.flatMap(Struct.get('fields')) }] as const);
            });
            yield* Effect.promise(async () => {
                await Workload.measure(bench, scripts, (workload) => [
                    workload(`shell.parse+script.invocations ${name} lines`, {
                        work: ({ source }) => run(Effect.flatMap(parse(source, { dialect }), Struct.get('invocations'))),
                        verify: (invocations, { argv }) => {
                            assert.deepStrictEqual(Array.getSomes(invocations.map(Struct.get('argv'))), argv);
                            const copies = invocations.filter((call) => call.runs('cp'));
                            assert.deepStrictEqual(
                                copies.map((call) => [call.hasFlag('-R'), call.arguments.operands.length]),
                                Array.replicate([true, 2], argv.filter(([program]) => program === 'cp').length),
                            );
                        },
                        digest: Array.map(({ argv }) => Option.getOrNull(argv)),
                    }),
                ]);
                await Workload.measure(bench, words, (workload) => [
                    workload(`script.expand ${name} words`, {
                        work: (input) => input.words.map((word) => input.script.expand(word)),
                        verify: (expansions, { fields }) =>
                            assert.deepStrictEqual(
                                expansions.flatMap((expansion) => expansion.fields.map(({ text }) => Option.getOrNull(text))),
                                fields,
                            ),
                    }),
                ]);
            });
        }).pipe(Effect.provide(layer), Effect.scoped, Effect.runPromise),
    );
});
