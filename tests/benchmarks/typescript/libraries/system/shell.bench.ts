import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { Script } from '@rasm/shell/syntax/script';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Context, Effect, Function, Layer, Option, Record, Result, Struct } from 'effect';
import { LangVariant } from 'sh-syntax';
import { processor } from 'sh-syntax/sync';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LINES = Array.make(10, 1000);
const WORDS = Array.make(100, 10_000);
const ENVIRONMENT = { HOME: '/Users/bench', PATH: '/usr/bin:/bin', WORKSPACE: '/workspace/rasm' };
const SHELL = Layer.effect(Shell, Shell.make({ processor })).pipe(Layer.provide(layer));
const DIALECTS = {
    POSIX: { variant: LangVariant.LangPOSIX, binary: '/bin/sh', tail: '"${artifact##*/}"', braces: false },
    Zsh: { variant: LangVariant.LangZsh, binary: '/bin/zsh', tail: '"${artifact:t}"', braces: true },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const dialectOf = ({ variant, binary, braces }: (typeof DIALECTS)[keyof typeof DIALECTS]) =>
    Function.pipe(Dialect.posix(binary, ENVIRONMENT), (posix) => new Dialect(Struct.assign(posix, { variant, options: { ...posix.options, braceexpand: braces }, builtins: new Set(['printf']), variables: new Map(Record.toEntries(Record.map(ENVIRONMENT, Option.some))) })));

const argvOf = <A>(invocations: readonly { readonly argv: Option.Option<A> }[]) => Array.filterMap(invocations, ({ argv }) => Result.fromOption(argv, Function.constVoid));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/shell', () => {
    it.for(Record.toEntries(DIALECTS))('%s WASM AST and invocation analysis', ([name, row], { bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(SHELL);
            const run = Effect.runPromiseWith(context);
            const shell = Context.get(context, Shell);
            const dialect = dialectOf(row);
            const rows = Array.map(LINES, (lines) => {
                const blocks = Array.makeBy(lines / 5, (index) => ({ project: `component-${index}`, groups: index + 10, extra: index * 3 }));
                const source = blocks.flatMap(({ project, groups, extra }) => [`project="${project}"`, 'artifact="${WORKSPACE}/${project}"', `count=$((${groups} + ${extra}))`, 'cp -R "${artifact}/src" "${artifact}/${MODE:-release}"', `printf '%s:%s\\n' ${row.tail} "$count"`]).join('\n');
                const argv = blocks.flatMap(({ project, groups, extra }) => [
                    ['cp', '-R', `${ENVIRONMENT.WORKSPACE}/${project}/src`, `${ENVIRONMENT.WORKSPACE}/${project}/release`],
                    ['printf', String.raw`%s:%s\n`, project, `${groups + extra}`],
                ]);
                const assertShape = ({ tree }: Script) => {
                    assert.strictEqual(tree.syntax.stmts.length, lines);
                    assert.strictEqual(tree.nodes('ArithmExp').length, blocks.length);
                    assert.isAbove(tree.links.size, lines);
                };
                return [
                    BenchmarkCase.async(bench, `shell.read ${lines} ${name} lines`, {
                        work: () => run(shell.read(source, { dialect })),
                        validate: assertShape,
                        fingerprint: ({ tree }) => [tree.links.size, tree.syntax],
                    }),
                    BenchmarkCase.async(bench, `script.invocations ${lines} ${name} lines`, {
                        work: () => run(shell.read(source, { dialect }).pipe(Effect.flatMap((script) => Effect.map(script.invocations, (invocations) => ({ script, invocations: invocations.flatMap(Struct.get('leaves')) }))))),
                        validate: ({ script, invocations }) => {
                            const copies = invocations.filter((invocation) => invocation.runs('cp'));
                            assertShape(script);
                            assert.deepStrictEqual(argvOf(invocations), argv);
                            assert.strictEqual(copies.length, blocks.length);
                            assert.isTrue(copies.every((invocation) => invocation.has('-R') && invocation.arguments.operands.length === 2));
                        },
                        fingerprint: ({ script, invocations }) => [script.tree.links.size, argvOf(invocations)],
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it.for(Record.toEntries(DIALECTS))('%s brace, parameter, and tilde expansion', ([name, row], { bench }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(SHELL);
            const shell = Context.get(context, Shell);
            const dialect = dialectOf(row);
            const rows = yield* Effect.forEach(WORDS, (count) =>
                Effect.gen(function* () {
                    const kinds = Array.makeBy(count, (index) =>
                        Array.getUnsafe(
                            [
                                { word: `{src,test}/component-${index}`, fields: row.braces ? [`src/component-${index}`, `test/component-${index}`] : [`{src,test}/component-${index}`] },
                                { word: `"\${WORKSPACE}/component-${index}/\${MODE:-release}"`, fields: [`${ENVIRONMENT.WORKSPACE}/component-${index}/release`] },
                                { word: `~/cache/component-${index}`, fields: [`${ENVIRONMENT.HOME}/cache/component-${index}`] },
                            ],
                            index % 3,
                        ),
                    );
                    const script = yield* shell.read(kinds.map(({ word }) => `printf '%s\\n' ${word}`).join('\n'), { dialect }).pipe(Effect.provide(context));
                    const words = script.tree.nodes('CallExpr').flatMap(({ args }) => args.slice(2));
                    return [
                        BenchmarkCase.sync(bench, `script.expand ${count} ${name} words`, {
                            work: () => words.map((word) => script.expand(word).expansion),
                            validate: (expansions) =>
                                assert.deepStrictEqual(
                                    expansions.flatMap((expansion) => (expansion._tag === 'Expanded' ? expansion.fields.map(({ text }) => Option.getOrUndefined(text)) : [undefined])),
                                    kinds.flatMap(Struct.get('fields')),
                                ),
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise),
    );
});
