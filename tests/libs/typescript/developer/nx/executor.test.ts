import { executor } from '@rasm/nx/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Formatter, MutableRef, Schema, Stream } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('executor.batch', () => {
    const batched = executor.batch(Schema.Struct({ label: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('default'))) }), (tasks) => Stream.fromIterable(tasks.map(({ id, options, project }) => ({ task: id, result: { success: true, terminalOutput: `${project.name}:${options.label}` } }))));

    it('runs both single-task calls and Nx batch TaskGraph calls through one stream implementation', async ({ workspace }) => {
        const graph = await workspace.write({ 'a/project.json': Formatter.formatJson({ name: 'a', targets: { check: { executor: 'nx:noop', options: { label: 'alpha' } } } }), 'b/project.json': Formatter.formatJson({ name: 'b', targets: { check: { executor: 'nx:noop', options: { label: 'beta' } } } }) }).graph({});

        const single = await workspace.execute(batched, { graph, project: 'a', target: 'check' });
        const batchResults = await workspace.batch(batched, { graph, projects: ['a', 'b'], target: 'check' });

        expect(single).toMatchObject({ success: true, task: 'a:check', result: { success: true, terminalOutput: 'a:alpha' } });
        expect(batchResults).toStrictEqual({ 'a:check': { success: true, terminalOutput: 'a:alpha' }, 'b:check': { success: true, terminalOutput: 'b:beta' } });
    });

    it('strips declared optionalKey and dryRun flags from __unparsed__ via static schema AST inspection while keeping unknown args', async ({ workspace }) => {
        const seen = MutableRef.make<readonly string[]>([]);
        const probed = executor(Schema.Struct({ dryRun: executor.dryRun, outputMode: Schema.optionalKey(Schema.String), strictMode: Schema.optionalKey(Schema.Boolean) }), function* ({ __unparsed__ }) {
            yield* Effect.sync(() => {
                MutableRef.set(seen, __unparsed__);
            });
        });
        const graph = await workspace.write({ 'a/project.json': '{ "name": "a", "targets": { "check": { "executor": "nx:noop" } } }' }).graph({});

        await probed({ __unparsed__: ['--dry-run', '--output-mode', 'json', '--strict-mode=true', '--keep-me', 'extra'] }, workspace.context({ graph, project: 'a', target: 'check' }));

        expect(MutableRef.get(seen)).toStrictEqual(['--keep-me', 'extra']);
    });
});
