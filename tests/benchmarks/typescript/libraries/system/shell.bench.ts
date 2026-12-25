import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Context, Effect, Layer, Option, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { assert, describe, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const ENVIRONMENT = { HOME: '/Users/bench', PATH: '/usr/bin:/bin', WORKSPACE: '/workspace/rasm' };

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/shell', () => {
    it.for([
        { shell: 'POSIX', binary: '/bin/sh', speaks: 'sh', braceexpand: false, tail: '"${artifact##*/}"' },
        { shell: 'Zsh', binary: '/bin/zsh', speaks: 'zsh', braceexpand: true, tail: '"${artifact:t}"' },
    ] as const)('$shell parse, command resolution, and word expansion', ({ shell: name, binary, speaks, braceexpand, tail }, { bench }) =>
        Effect.gen(function* () {
            const context = yield* Shell.layer({ processor }).pipe(Layer.provide(layer), Layer.build);
            const run = Effect.runPromiseWith(context);
            const shell = Context.get(context, Shell);
            const dialect = Dialect.of(speaks, { binary, environment: ENVIRONMENT });
            const scripts = [10, 100].map((lines) => {
                const blocks = Array.makeBy(lines / 5, (index) => ({ project: `component-${index}`, groups: index + 10, extra: index * 3 }));
                return [
                    lines,
                    {
                        source: blocks.flatMap(({ project, groups, extra }) => [`project="${project}"`, 'artifact="${WORKSPACE}/${project}"', `count=$((${groups} + ${extra}))`, 'cp -R "${artifact}/src" "${artifact}/${MODE:-release}"', `printf '%s:%s\\n' ${tail} "$count"`]).join('\n'),
                        argv: blocks.flatMap(({ project, groups, extra }) => [
                            ['cp', '-R', `${ENVIRONMENT.WORKSPACE}/${project}/src`, `${ENVIRONMENT.WORKSPACE}/${project}/release`],
                            ['printf', String.raw`%s:%s\n`, project, `${groups + extra}`],
                        ]),
                    },
                ] as const;
            });
            const words = yield* Effect.forEach([20, 200], (count) =>
                Effect.gen(function* () {
                    const written = Array.makeBy(count / 4, (index) => [
                        { word: `{src,test}/component-${index}`, fields: braceexpand ? [`src/component-${index}`, `test/component-${index}`] : [`{src,test}/component-${index}`] },
                        { word: `"\${WORKSPACE}/component-${index}/\${MODE:-release}"`, fields: [`${ENVIRONMENT.WORKSPACE}/component-${index}/release`] },
                        { word: `~/cache/component-${index}`, fields: [`${ENVIRONMENT.HOME}/cache/component-${index}`] },
                        { word: `"$((${index} + 10))"`, fields: [`${index + 10}`] },
                    ]).flat();
                    const script = yield* shell.parse(`printf '%s\\n' ${written.map(Struct.get('word')).join(' ')}`, { dialect });
                    return [count, { script, words: script.tree.nodes('CallExpr').flatMap(({ args }) => args.slice(2)), fields: written.flatMap(Struct.get('fields')) }] as const;
                }),
            ).pipe(Effect.provide(context));
            yield* Effect.promise(async () => {
                await Workload.measure(bench, scripts, (workload) => [
                    workload(`shell.parse+script.invocations ${name} lines`, {
                        work: ({ source }) => run(Effect.flatMap(shell.parse(source, { dialect }), Struct.get('invocations'))),
                        verify: (invocations, { argv }) => {
                            const copies = invocations.filter((invocation) => invocation.runs('cp'));
                            assert.deepStrictEqual(Array.getSomes(invocations.map(Struct.get('argv'))), argv);
                            assert.deepStrictEqual(
                                copies.map((invocation) => [invocation.hasFlag('-R'), invocation.arguments.operands.length]),
                                Array.replicate([true, 2], argv.length / 2),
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
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
