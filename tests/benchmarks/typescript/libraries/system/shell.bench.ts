import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Context, Effect, identity, Layer, Option, Record, Struct } from 'effect';
import { LangVariant } from 'sh-syntax';
import { processor } from 'sh-syntax/sync';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENVIRONMENT = { HOME: '/Users/bench', PATH: '/usr/bin:/bin', WORKSPACE: '/workspace/rasm' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/shell', () => {
    it.for([
        { shell: 'POSIX', binary: '/bin/sh', variant: LangVariant.LangPOSIX, braceexpand: false, tail: '"${artifact##*/}"' },
        { shell: 'Zsh', binary: '/bin/zsh', variant: LangVariant.LangZsh, braceexpand: true, tail: '"${artifact:t}"' },
    ])('$shell parse, command resolution, and word expansion', ({ shell: name, binary, variant, braceexpand, tail }, { bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(Shell.make({ processor }).pipe(Layer.effect(Shell), Layer.provide(layer)));
            const run = Effect.runPromiseWith(context);
            const shell = Context.get(context, Shell);
            const posix = Dialect.posix(binary, ENVIRONMENT);
            const dialect = new Dialect(Struct.assign(posix, { variant, options: { ...posix.options, braceexpand }, builtins: new Set(['printf']), variables: new Map(Record.toEntries(Record.map(ENVIRONMENT, Option.some))) }));
            const scripts = [100, 1000].map((lines) => {
                const blocks = Array.makeBy(lines / 5, (index) => ({ project: `component-${index}`, groups: index + 10, extra: index * 3 }));
                return [
                    lines,
                    {
                        lines,
                        source: blocks.flatMap(({ project, groups, extra }) => [`project="${project}"`, 'artifact="${WORKSPACE}/${project}"', `count=$((${groups} + ${extra}))`, 'cp -R "${artifact}/src" "${artifact}/${MODE:-release}"', `printf '%s:%s\\n' ${tail} "$count"`]).join('\n'),
                        argv: blocks.flatMap(({ project, groups, extra }) => [
                            ['cp', '-R', `${ENVIRONMENT.WORKSPACE}/${project}/src`, `${ENVIRONMENT.WORKSPACE}/${project}/release`],
                            ['printf', String.raw`%s:%s\n`, project, `${groups + extra}`],
                        ]),
                    },
                ] as const;
            });
            const words = yield* Effect.forEach([100, 1000], (count) =>
                Effect.gen(function* () {
                    const written = Array.makeBy(count / 4, (index) => [
                        { word: `{src,test}/component-${index}`, fields: braceexpand ? [`src/component-${index}`, `test/component-${index}`] : [`{src,test}/component-${index}`] },
                        { word: `"\${WORKSPACE}/component-${index}/\${MODE:-release}"`, fields: [`${ENVIRONMENT.WORKSPACE}/component-${index}/release`] },
                        { word: `~/cache/component-${index}`, fields: [`${ENVIRONMENT.HOME}/cache/component-${index}`] },
                        { word: `"$((${index} + 10))"`, fields: [`${index + 10}`] },
                    ]).flat();
                    const script = yield* shell.read(`printf '%s\\n' ${written.map(Struct.get('word')).join(' ')}`, { dialect });
                    return [count, { script, words: script.tree.nodes('CallExpr').flatMap(({ args }) => args.slice(2)), fields: written.flatMap(Struct.get('fields')) }] as const;
                }),
            ).pipe(Effect.provide(context));
            yield* Effect.promise(async () => {
                await Workload.measure(bench, scripts, (workload) => [
                    workload(`shell.read ${name} lines`, {
                        work: ({ source }) => run(shell.read(source, { dialect })),
                        verify: ({ tree }, { lines, argv }) => assert.deepStrictEqual([tree.syntax.stmts.length, tree.nodes('CallExpr').length, tree.nodes('ArithmExp').length], [lines, lines, argv.length / 2]),
                        digest: ({ tree }) => [tree.links.size, tree.syntax],
                        cost: identity,
                    }),
                    workload(`shell.read+script.invocations ${name} lines`, {
                        work: ({ source }) =>
                            run(
                                shell.read(source, { dialect }).pipe(
                                    Effect.flatMap(({ invocations }) => invocations),
                                    Effect.map(Array.flatMap(Struct.get('leaves'))),
                                ),
                            ),
                        verify: (invocations, { argv }) => {
                            const copies = invocations.filter((invocation) => invocation.runs('cp'));
                            assert.deepStrictEqual(Array.getSomes(invocations.map(Struct.get('argv'))), argv);
                            assert.deepStrictEqual(
                                copies.map((invocation) => [invocation.has('-R'), invocation.arguments.operands.length]),
                                Array.replicate([true, 2], argv.length / 2),
                            );
                        },
                        digest: Array.map(({ argv }) => Option.getOrNull(argv)),
                        cost: identity,
                    }),
                ]);
                await Workload.measure(bench, words, (workload) => [
                    workload(`script.expand ${name} words`, {
                        work: (input) => input.words.map((word) => input.script.expand(word).expansion),
                        verify: (expansions, { fields }) =>
                            assert.deepStrictEqual(
                                expansions.flatMap((expansion) => (expansion._tag === 'Expanded' ? expansion.fields.map(({ text }) => Option.getOrNull(text)) : [null])),
                                fields,
                            ),
                        cost: identity,
                    }),
                ]);
            });
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
