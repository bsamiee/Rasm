import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { Script } from '@rasm/shell/syntax/script';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Layer, Option, Record, Struct } from 'effect';
import { LangVariant } from 'sh-syntax';
import { processor } from 'sh-syntax/sync';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENVIRONMENT = { HOME: '/Users/bench', PATH: '/usr/bin:/bin', WORKSPACE: '/workspace/rasm' };
const SHELL_LAYER = Layer.effect(Shell, Shell.make({ processor })).pipe(Layer.provide(layer));
const DIALECTS = {
    POSIX: { variant: LangVariant.LangPOSIX, binary: '/bin/sh', tail: '"${artifact##*/}"' },
    Zsh: { variant: LangVariant.LangZsh, binary: '/bin/zsh', tail: '"${artifact:t}"' },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const fixture = (lines: number, tail: string) => {
    const blocks = Array.makeBy(lines / 5, (index) => ({ project: `component-${index}`, groups: index + 10, extra: index * 3 }));
    return {
        source: blocks.flatMap(({ project, groups, extra }) => [`project="${project}"`, 'artifact="${WORKSPACE}/${project}"', `count=$((${groups} + ${extra}))`, 'cp -R "${artifact}/src" "${artifact}/${MODE:-release}"', `printf '%s:%s\\n' ${tail} "$count"`]).join('\n'),
        argv: blocks.flatMap(({ project, groups, extra }) => [
            ['cp', '-R', `${ENVIRONMENT.WORKSPACE}/${project}/src`, `${ENVIRONMENT.WORKSPACE}/${project}/release`],
            ['printf', String.raw`%s:%s\n`, project, String(groups + extra)],
        ]),
        lines,
        blocks: blocks.length,
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/shell WASM AST and invocation analysis', () => {
    it.for(Record.toEntries(DIALECTS))('%s parse and resolve 10/500-line scripts', async ([name, { variant, binary, tail }], { bench }) => {
        const shell = await Effect.runPromise(Shell.use(Effect.succeed).pipe(Effect.provide(SHELL_LAYER)));
        const posix = Dialect.posix(binary, ENVIRONMENT);
        const selected = new Dialect(Struct.assign(posix, { variant, builtins: new Set(['printf']), variables: new Map(Record.toEntries(Record.map(ENVIRONMENT, Option.some))) }));
        const rows = Array.map(Array.make(10, 500), (lines) => {
            const expected = fixture(lines, tail);
            const read = () => shell.read(expected.source, { dialect: selected });
            const assertShape = ({ tree }: Script) => {
                assert.strictEqual(tree.syntax.stmts.length, expected.lines);
                assert.strictEqual(tree.nodes('ArithmExp').length, expected.blocks);
                assert.isAbove(tree.links.size, expected.lines);
            };
            return [
                BenchmarkCase.async(bench, `${name} parse+index ${lines} lines`, { work: () => Effect.runPromise(read()), validate: assertShape, fingerprint: ({ tree }) => [tree.links.size, tree.syntax] }),
                BenchmarkCase.async(bench, `${name} parse+expand+arguments ${lines} lines`, {
                    work: () => Effect.runPromise(read().pipe(Effect.flatMap((script) => Effect.map(script.invocations, (invocations) => ({ script, invocations: invocations.flatMap(({ leaves }) => leaves) }))))),
                    validate: ({ script, invocations }) => {
                        const argv = Array.getSomes(invocations.map(Struct.get('argv')));
                        const copies = invocations.filter((invocation) => invocation.runs('cp'));
                        assertShape(script);
                        assert.strictEqual(argv.length, invocations.length);
                        assert.deepStrictEqual(argv, expected.argv);
                        assert.strictEqual(copies.length, expected.blocks);
                        assert.isTrue(copies.every((invocation) => invocation.has('-R') && invocation.arguments.operands.length === 2));
                    },
                    fingerprint: ({ script, invocations }) => [script.tree.links.size, Array.getSomes(invocations.map(Struct.get('argv')))],
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
