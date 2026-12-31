import process from 'node:process';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Formatter, MutableRef, Option, Record, Schema, Stream, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('decode', ({ workspace }) => async (raw: object) => {
    const optionsRef = MutableRef.make(Option.none<{ readonly dryRun: boolean; readonly __unparsed__: readonly string[]; readonly outputMode?: string; readonly strictMode?: boolean }>());

    const read = executor(Schema.Struct({ dryRun: executor.dryRun, outputMode: Schema.optionalKey(Schema.String), strictMode: Schema.optionalKey(Schema.Boolean) }), function* (options) {
        yield* Effect.sync(() => MutableRef.set(optionsRef, Option.some(options)));
    });

    const graph = await workspace.write({ 'app/project.json': '{ "name": "app", "targets": { "check": { "executor": "nx:noop" } } }' }).graph({});
    await read(raw, workspace.context({ graph, project: 'app', target: 'check' }));
    return optionsRef.pipe(MutableRef.get, Option.getOrThrow);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('executor', () => {
    test.for([
        { case: 'a flag, its negation, and a camel-cased name', words: ['--dry-run', '--no-strict-mode', '--strictMode'], forwarded: [] },
        { case: 'a value beside or within its option', words: ['--output-mode', 'json', '--output-mode=text', '--strict-mode=true'], forwarded: [] },
        { case: 'words of the tool among its own options', words: ['--fix', '--strict-mode', 'src/a.ts', '--reporter', 'json', '--output-mode-extra=plain'], forwarded: ['--fix', 'src/a.ts', '--reporter', 'json', '--output-mode-extra=plain'] },
    ])('forwards only $forwarded given $case and preserves decoded Nx options', async ({ words, forwarded }, { decode }) => {
        const options = { dryRun: true, outputMode: 'xml', strictMode: false };

        await expect(decode({ ...options, __unparsed__: words })).resolves.toStrictEqual({ ...options, __unparsed__: forwarded });
    });

    test.for([
        { variable: 'true', options: {}, dryRun: true },
        { variable: 'true', options: { dryRun: false }, dryRun: false },
        { variable: 'false', options: { dryRun: true }, dryRun: true },
        { variable: undefined, options: {}, dryRun: false },
    ])('previews ($dryRun) where NX_DRY_RUN is $variable and options state $options', async ({ variable, options, dryRun }, { decode }) => {
        vi.stubEnv('NX_DRY_RUN', variable);

        await expect(decode(options)).resolves.toHaveProperty('dryRun', dryRun);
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

    test('runs a task in one shard alone, a task its runner splits in every shard, and a task of another system in none, keeping the word from each tool', async ({ workspace }) => {
        const splitting = executor.batch(Schema.Struct({ splits: Schema.Boolean }), (tasks) => Stream.fromIterable(tasks.map(({ id, launch, options }) => ({ task: id, result: { success: true, terminalOutput: `ran ${launch.shard.join('')} ${options.__unparsed__.join(' ')}` } }))), Struct.get('splits'));
        const whole = Array.makeBy(8, (index) => `whole${index}`);
        const targetsByProject = { ...Record.fromIterableWith(whole, (name) => [name, {}]), split: { options: { splits: true } }, elsewhere: { metadata: { platforms: NxWorkspace.Platform.literals.filter((system) => system !== process.platform) } } };
        const graph = await workspace.write(Record.mapEntries(targetsByProject, (target, name) => [`${name}/project.json`, Formatter.formatJson({ name, targets: { check: { executor: 'nx:noop', options: { splits: false }, ...target } } })])).graph({});

        const shards = await globalThis.Array.fromAsync(['1/3', '2/3', '3/3'], (shard) => workspace.batch(splitting, { graph, projects: ['split', 'elsewhere', ...whole], target: 'check' }, { shard, __unparsed__: [`--shard=${shard}`, '--bail'] }));
        const outputsOf = (name: string) => shards.flatMap((results) => [results[`${name}:check`]?.terminalOutput ?? 'absent']).filter((output) => !output.startsWith('row: '));

        expect({ whole: whole.map((name) => outputsOf(name).length), shared: new Set(whole.flatMap(outputsOf)).size > 1, split: outputsOf('split'), elsewhere: outputsOf('elsewhere') }).toStrictEqual({
            whole: whole.map(() => 1),
            shared: true,
            split: ['ran 1/3 --bail', 'ran 2/3 --bail', 'ran 3/3 --bail'],
            elsewhere: [],
        });
    });

    test('refuses a shard past the count it states', async ({ workspace }) => {
        const graph = await workspace.write(labelled('a', 'alpha')).graph({});

        await expect(workspace.batch(batched, { graph, projects: ['a'], target: 'check' }, { shard: '3/2' })).rejects.toThrow('a shard among those it counts');
    });
});
