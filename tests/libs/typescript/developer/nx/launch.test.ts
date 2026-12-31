import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { runExecutor } from '@rasm/nx/executors/run/executor';
import { Plugin } from '@rasm/nx/plugin';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const RECORDING = [execPath, '--eval', "fs.writeFileSync('seen.json', JSON.stringify({ words: process.argv.slice(1), environment: process.env }))", '--'];

// --- [TYPES] ---------------------------------------------------------------------------

const Seen = Schema.fromJsonString(Schema.Struct({ words: Schema.Array(Schema.String), environment: Schema.Record(Schema.String, Schema.String) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const readSeen = (root: string) => Schema.decodeSync(Seen)(readFileSync(join(root, 'seen.json'), 'utf-8'));

const test = Workspace.it.extend('launchTask', ({ workspace }) => async ({ launch = {}, metadata = {}, options = {}, overrides = {} }: { readonly launch?: object; readonly metadata?: object; readonly options?: object; readonly overrides?: object }) => {
    const target = { executor: '@rasm/nx:run', options: { commands: [RECORDING], ...options }, metadata: { launch: { module: '@rasm/nx/launch', ...launch } } };
    const graph = await workspace.write({ 'nx.json': '{ "pluginsConfig": { "@rasm/nx": { "hostChannels": { "engine": ["containers"] } } } }', 'app/project.json': Formatter.formatJson({ name: 'app', metadata, targets: { test: target } }) }).graph({});
    await workspace.execute(runExecutor, { graph, project: 'app', target: 'test' }, overrides);
    return readSeen(workspace.root);
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('launched tasks', () => {
    const randomSeed = { flags: ['--shuffle-seed'], environment: 'SUITE_SEED' };

    test.for([
        { case: 'a word', overrides: { __unparsed__: ['--seed', '17', '--only', 'a'] } },
        { case: 'a word holding its value', overrides: { __unparsed__: ['--seed=17', '--only', 'a'] } },
        { case: 'an option', overrides: { seed: 17, __unparsed__: ['--seed=17', '--only', 'a'] } },
    ])('take the seed the run states as $case, in the flag and the variable of the tool', async ({ overrides }, { launchTask }) => {
        const { words, environment } = await launchTask({ launch: { randomSeed }, overrides });

        expect([words, environment['SUITE_SEED']]).toStrictEqual([['--shuffle-seed=17', '--only', 'a'], '17']);
    });

    test('draw one seed from the hash of the task, the same on every run of it', async ({ launchTask }) => {
        const first = await launchTask({ launch: { randomSeed } });
        const second = await launchTask({ launch: { randomSeed } });

        expect(first.words).toStrictEqual([expect.stringMatching(/^--shuffle-seed=\d+$/v)]);
        expect(second.words).toStrictEqual(first.words);
    });

    test('draw another seed on each run of the explore target a suite with a seed gains', async ({ workspace }) => {
        const suites = Plugin({ name: 'suites', module: import.meta.url, glob: 'app/project.json', options: Schema.Struct({}), nodes: () => () => ({ projects: { app: { targets: [{ verb: 'test', randomSeed, target: { executor: '@rasm/nx:run', options: { commands: [RECORDING] } } }] } } }) });
        const graph = await workspace.write({ 'app/project.json': '{ "name": "app" }' }).graph(suites);
        const explore = async () => {
            await workspace.execute(runExecutor, { graph, project: 'app', target: 'explore' });
            return readSeen(workspace.root).words;
        };

        const first = await explore();
        const second = await explore();

        expect([first, second]).toStrictEqual([[expect.stringMatching(/^--shuffle-seed=\d+$/v)], [expect.stringMatching(/^--shuffle-seed=\d+$/v)]]);
        expect(second).not.toStrictEqual(first);
    });

    test('forward a seed of the tool itself where the policy draws none', async ({ launchTask }) => {
        await expect(launchTask({ overrides: { __unparsed__: ['--seed', '17'] } })).resolves.toHaveProperty('words', ['--seed', '17']);
    });

    test.for([
        { case: 'no channel', input: {}, containers: false },
        { case: 'a channel of its options', input: { options: { channels: ['containers'] } }, containers: true },
        { case: 'a channel of its project', input: { metadata: { channels: ['containers'] } }, containers: true },
        { case: 'a channel of its host', input: { metadata: { host: 'engine' } }, containers: true },
    ])('see a home and temporary folder of their own and the variables of $case', async ({ input, containers }, { launchTask }) => {
        vi.stubEnv('TESTCONTAINERS_HOST_OVERRIDE', 'engine.example');
        vi.stubEnv('OTEL_SERVICE_NAME', 'owner');
        vi.stubEnv('SUITE_MODE', 'kept');

        const { environment } = await launchTask(input);

        expect([environment['SUITE_MODE'], environment['OTEL_SERVICE_NAME'], environment['TESTCONTAINERS_HOST_OVERRIDE'], environment['HOME'] === homedir(), environment['HOME'] === join(environment['TMPDIR'] ?? '', 'home')]).toStrictEqual(['kept', undefined, containers ? 'engine.example' : undefined, false, true]);
    });
});
