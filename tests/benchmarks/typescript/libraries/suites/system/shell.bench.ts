import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { Script } from '@rasm/shell/syntax/script';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Sink } from '@rasm/testing/bench/sink';
import { Array, Effect, Formatter, Layer, Option, Record, Struct } from 'effect';
import { LangVariant } from 'sh-syntax';
import { processor } from 'sh-syntax/sync';
import { describe, it } from 'vitest';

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

const analyze = (script: Script) => Effect.map(script.invocations, (invocations) => ({ script, invocations: invocations.flatMap(({ leaves }) => leaves) }));

const verify = ({ script, invocations }: Effect.Success<ReturnType<typeof analyze>>, expected: ReturnType<typeof fixture>) => {
    const { tree } = script;
    const count = tree.links.size;
    const argv = Array.getSomes(invocations.map((invocation) => invocation.argv));
    Oracle.verify('shell.ast-shape', tree.syntax.stmts.length === expected.lines && tree.nodes('ArithmExp').length === expected.blocks && count > expected.lines);
    Oracle.verify('shell.argv', argv.length === expected.argv.length && hash('sha256', Formatter.formatJson(argv)) === hash('sha256', Formatter.formatJson(expected.argv)), Formatter.formatJson(argv.slice(0, 2)));
    Oracle.verify('shell.arguments', invocations.filter((invocation) => invocation.runs('cp')).length === expected.blocks && invocations.filter((invocation) => invocation.runs('cp')).every((invocation) => invocation.has('-R') && invocation.arguments.operands.length === 2));
    return hash('sha256', Formatter.formatJson([count, argv]));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/shell WASM AST and invocation analysis', () => {
    it.for(Record.toEntries(DIALECTS))('%s parse and resolve 10/500-line scripts', async ([name, { variant, binary, tail }], { bench }) => {
        const shell = await Effect.runPromise(Shell.use(Effect.succeed).pipe(Effect.provide(SHELL_LAYER)));
        const posix = Dialect.posix(binary, ENVIRONMENT);
        const selected = new Dialect(Struct.assign(posix, { variant, builtins: new Set(['printf']), variables: new Map(Record.toEntries(Record.map(ENVIRONMENT, Option.some))) }));
        const cases = await Promise.all(
            [10, 500].map(async (lines) => {
                const expected = fixture(lines, tail);
                const read = () => shell.read(expected.source, { dialect: selected });
                const resolve = () => Effect.runPromise(read().pipe(Effect.flatMap(analyze)));
                const digest = verify(await resolve(), expected);
                return { lines, expected, read, resolve, digest };
            }),
        );
        const registrations = cases.map(({ lines, read, resolve }) => [
            bench(`${name} parse+index ${lines} lines`, async () => {
                const { tree } = await Effect.runPromise(read());
                return Sink.consume([tree.links.size, tree.syntax]);
            }),
            bench(`${name} parse+expand+arguments ${lines} lines`, async () => {
                const { script, invocations } = await resolve();
                return Sink.consume([script.tree.links.size, invocations.map(({ argv }) => Option.getOrThrow(argv))]);
            }),
        ]);
        const results = await bench.compare(...registrations.flat());
        Array.zip(Array.getUnsafe(registrations, 0), Array.getUnsafe(registrations, registrations.length - 1)).forEach((pair) => Oracle.scale(results, pair));
        await Promise.all(
            cases.map(async ({ expected, resolve, digest }) => {
                Oracle.verify('shell.replay-digest', verify(await resolve(), expected) === digest);
            }),
        );
    });
});
