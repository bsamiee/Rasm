import { executor } from '@rasm/nx/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, MutableRef, Option, Schema, Stream, Effect } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('decoded', ({ workspace }) => async (raw: object) => {
    const seen = MutableRef.make(Option.none<{ readonly dryRun: boolean; readonly __unparsed__: readonly string[]; readonly outputMode?: string; readonly strictMode?: boolean }>());
    const read = executor(Schema.Struct({ dryRun: executor.dryRun, outputMode: Schema.optionalKey(Schema.String), strictMode: Schema.optionalKey(Schema.Boolean) }), function* (options) {
        yield* Effect.sync(() => MutableRef.set(seen, Option.some(options)));
    });
    const graph = await workspace.write({ 'app/project.json': '{ "name": "app", "targets": { "check": { "executor": "nx:noop" } } }' }).graph({});
    await read(raw, workspace.context({ graph, project: 'app', target: 'check' }));
    return seen.pipe(MutableRef.get, Option.getOrThrow);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('executor', () => {
    test.for([
        { case: 'a flag, its negation, and a camel-cased name', words: ['--dry-run', '--no-strict-mode', '--strictMode'], forwarded: [] },
        { case: 'a value beside or within its option', words: ['--output-mode', 'json', '--output-mode=text', '--strict-mode=true'], forwarded: [] },
        { case: 'words of the tool among its own options', words: ['--fix', '--strict-mode', 'src/a.ts', '--reporter', 'json', '--output-mode-extra=plain'], forwarded: ['--fix', 'src/a.ts', '--reporter', 'json', '--output-mode-extra=plain'] },
    ])('forwards only $forwarded given $case and preserves decoded Nx options', async ({ words, forwarded }, { decoded }) => {
        const options = { dryRun: true, outputMode: 'xml', strictMode: false };

        await expect(decoded({ ...options, __unparsed__: words })).resolves.toStrictEqual({ ...options, __unparsed__: forwarded });
    });

    test.for([
        { variable: 'true', stated: {}, dryRun: true },
        { variable: 'true', stated: { dryRun: false }, dryRun: false },
        { variable: 'false', stated: { dryRun: true }, dryRun: true },
        { variable: undefined, stated: {}, dryRun: false },
    ])('previews ($dryRun) where NX_DRY_RUN is $variable and options state $stated', async ({ variable, stated, dryRun }, { decoded }) => {
        vi.stubEnv('NX_DRY_RUN', variable);

        await expect(decoded(stated)).resolves.toHaveProperty('dryRun', dryRun);
    });

    test('refuses an option its schema rejects, naming the option', async ({ decoded }) => {
        await expect(decoded({ outputMode: 3 })).rejects.toThrow(/at \["outputMode"\]/v);
    });
});

describe('executor.batch', () => {
    const batched = executor.batch(Schema.Struct({ label: Schema.String }), (tasks) => Stream.fromIterable(tasks.map(({ id, options, project }) => ({ task: id, result: { success: options.label !== 'refused', terminalOutput: `${project.name} ${options.label}` } }))));
    const labelled = (name: string, label: string) => ({ [`${name}/project.json`]: Formatter.formatJson({ name, targets: { check: { executor: 'nx:noop', options: { label } } } }) });

    test('answers one task and each task of a batch with its own options and outcome, printing the output of a task run alone', async ({ workspace }) => {
        const printed = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const graph = await workspace.write({ ...labelled('a', 'alpha'), ...labelled('b', 'refused') }).graph({});

        const single = await workspace.execute(batched, { graph, project: 'a', target: 'check' });
        const batch = await workspace.batch(batched, { graph, projects: ['a', 'b'], target: 'check' });

        expect(single).toMatchObject({ success: true, task: 'a:check', result: { success: true, terminalOutput: 'a alpha' } });
        expect(batch).toStrictEqual({ 'a:check': { success: true, terminalOutput: 'a alpha' }, 'b:check': { success: false, terminalOutput: 'b refused' } });
        expect(printed.mock.calls).toStrictEqual([['a alpha']]);
    });
});
