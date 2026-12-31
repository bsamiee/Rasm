import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import process, { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { parseJson } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const REMOTES = NxWorkspace.Platform.literals.filter((system) => system !== process.platform);
const [ELSEWHERE, OTHER] = REMOTES;

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const systems = `import { dirname } from 'node:path';
import { Plugin } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/plugin'))};
import { Schema } from ${Formatter.formatJson(import.meta.resolve('effect'))};
export const { name, createNodes } = Plugin({
    name: 'systems',
    module: import.meta.url,
    glob: '*/project.json',
    options: Schema.Struct({}),
    nodes: () => (file) => ({
        projects: {
            [dirname(file)]: {
                targets: Object.entries(${Formatter.formatJson({ far: { '': ELSEWHERE }, both: { portable: process.platform, native: ELSEWHERE, shaders: ELSEWHERE } })}[dirname(file)] ?? { '': process.platform }).map(([variant, system]) => ({
                    verb: 'check',
                    ...(variant !== '' && { variant, merge: true }),
                    platforms: [system],
                    target: { executor: ${Formatter.formatJson(`${NxWorkspace.ownManifest.name}:run`)}, options: { commands: [['true']] } },
                })),
            },
        },
    }),
});\n`;

const projects = Record.fromIterableWith(['near', 'far', 'reader', 'apart', 'aside'], (name) => [`${name}/project.json`, Formatter.formatJson({ name, ...(name === 'reader' && { implicitDependencies: ['far'] }) })]);

// --- [TESTS] ---------------------------------------------------------------------------

describe('a call handed back to the system of its caller', () => {
    it.for([
        { call: ['run-many', '-t', 'check'], selected: ['far', 'reader'] },
        { call: ['run-many', '-t', 'check', '--exclude=reader,near'], selected: ['far'] },
        { call: ['run-many', '-t', 'check', '--exclude', '!far'], selected: ['far'] },
        { call: ['run', 'far:check'], selected: ['far'] },
    ])('selects $selected of what $call named', { concurrent: true }, async ({ call, selected }, { workspace }) => {
        const commands = join(workspace.root, 'hand-back');
        workspace
            .install(import.meta.resolve('nx/package.json'), import.meta.resolve('@rasm/nx/package.json'), import.meta.resolve('@rasm/nx-workspace/package.json'))
            .write({ 'package.json': '{ "name": "repo", "private": true }', 'nx.json': Formatter.formatJson({ plugins: ['@rasm/nx-workspace', './systems.mjs'] }), 'systems.mjs': systems, 'hand-back': '', ...projects });
        await workspace.run(execPath, [NX, ...call], { env: { CALLER_PLATFORM: ELSEWHERE, NAVGAN_HAND_BACK: commands, NX_ISOLATE_PLUGINS: 'false' } });

        workspace.commands({ npm: 'exit 0', nx: `exec '${execPath}' '${NX}' "$@" --graph=stdout` });
        const { stdout } = await workspace.run('sh', [commands], { env: { NX_ISOLATE_PLUGINS: 'false', PATH: process.env['PATH'] } });

        const { tasks } = parseJson<{ readonly tasks: { readonly tasks: Record.ReadonlyRecord<string, { readonly target: { readonly project: string } }> } }>(stdout);

        expect(
            Record.values(tasks.tasks)
                .map(({ target }) => target.project)
                .toSorted(),
        ).toStrictEqual(selected);
    });

    it.for([
        { packages: 'as the lock file states them', current: true, called: ['--config.verify-deps-before-run=error exec true'] },
        { packages: 'behind the lock file', current: false, called: ['--config.verify-deps-before-run=error exec true', 'install --frozen-lockfile'] },
    ])('has pnpm install only where the packages of the caller stand $packages: $current', { concurrent: true }, async ({ current, called }, { workspace }) => {
        const commands = join(workspace.root, 'hand-back');
        workspace
            .install(import.meta.resolve('nx/package.json'), import.meta.resolve('@rasm/nx/package.json'), import.meta.resolve('@rasm/nx-workspace/package.json'))
            .write({
                'package.json': '{ "name": "repo", "private": true }',
                'pnpm-lock.yaml': "lockfileVersion: '9.0'\n\nimporters:\n\n  .: {}\n",
                'node_modules/.modules.yaml': '',
                'nx.json': Formatter.formatJson({ plugins: ['@rasm/nx-workspace', './systems.mjs'] }),
                'systems.mjs': systems,
                'hand-back': '',
                calls: '',
                ...projects,
            });
        await workspace.run(execPath, [NX, 'run', 'far:check'], { env: { CALLER_PLATFORM: ELSEWHERE, NAVGAN_HAND_BACK: commands, NX_ISOLATE_PLUGINS: 'false' } });

        workspace.commands({ pnpm: `echo "$*" >> calls; [ "$1" = install ] || exit ${current ? 0 : 1}`, nx: 'echo ran' });
        const { stdout } = await workspace.run('sh', [commands], { env: { PATH: process.env['PATH'] } });

        expect({ called: readFileSync(join(workspace.root, 'calls'), 'utf-8').trimEnd().split('\n'), printed: stdout }).toStrictEqual({ called, printed: 'ran\n' });
    });
});

describe('a run that leaves targets to another system', () => {
    const files = { 'package.json': '{ "name": "repo", "private": true }', 'nx.json': Formatter.formatJson({ plugins: ['@rasm/nx-workspace', './systems.mjs'] }), 'systems.mjs': systems, 'hand-back': '', ...projects, 'both/project.json': '{ "name": "pair.both" }' };
    const packages = ['nx/package.json', '@rasm/nx/package.json', '@rasm/nx-workspace/package.json'].map((manifest) => import.meta.resolve(manifest));
    const unchecked = `unchecked: pair.both:check--native (${ELSEWHERE}) pair.both:check--shaders (${ELSEWHERE})`;

    it.for([
        { project: 'pair.both', reached: 'no machine', env: {} },
        { project: 'pair.both', reached: 'a machine its caller hands the targets on to', env: { CALLER_PLATFORM: process.platform, REMOTE_PLATFORMS: ELSEWHERE, NAVGAN_HAND_BACK: 'hand-back' } },
        { project: 'both', reached: 'no machine', env: {} },
    ])('ends a check of $project with its unchecked targets, with $reached of their system in reach', { concurrent: true }, async ({ project, env }, { workspace }) => {
        workspace.install(...packages).write(files);

        const { stdout } = await workspace.run(execPath, [NX, 'check', project], { env: { NX_ISOLATE_PLUGINS: 'false', ...env } });

        expect(stdout.trimEnd().split('\n').at(-1)).toBe(unchecked);
    });

    it('lists the targets of a call that names no project and calls none unchecked', { concurrent: true }, async ({ workspace }) => {
        workspace.install(...packages).write(files);

        const { stdout } = await workspace.run(execPath, [NX, 'run-many', '-t', 'check'], { env: { NX_ISOLATE_PLUGINS: 'false' } });

        expect(
            stdout
                .split('\n')
                .filter((line) => /^(?:not run|unchecked):/v.test(line))
                .toSorted(),
        ).toStrictEqual(['far:check', 'pair.both:check--native', 'pair.both:check--shaders'].map((id) => `not run: ${id}, runs on ${ELSEWHERE}`));
    });

    it.for([
        { machine: 'gave no result', status: 125, last: unchecked },
        { machine: 'ran them', status: 0, last: 'ran on the other machine' },
    ])('ends a call handed on to a machine that $machine with $last', { concurrent: true }, async ({ status, last }, { workspace }) => {
        workspace.install(...packages).write(files);
        await workspace.run(execPath, [NX, 'check', 'pair.both'], { env: { NX_ISOLATE_PLUGINS: 'false', CALLER_PLATFORM: process.platform, REMOTE_PLATFORMS: ELSEWHERE, NAVGAN_HAND_BACK: 'hand-back' } });

        workspace.commands({ 'run-on': `echo 'ran on the other machine'; exit ${status}` });
        const { stdout } = await workspace.run('sh', ['hand-back'], { env: { PATH: process.env['PATH'] } });

        expect(stdout.trimEnd().split('\n').at(-1)).toBe(last);
    });

    it('batches matching projects by remote system, configuration and exact forwarded arguments', { concurrent: true }, async ({ workspace }) => {
        const remote = { executor: 'nx:noop', metadata: { platforms: [ELSEWHERE] } };

        const targets = {
            build: { executor: 'nx:noop', dependsOn: ['build--pack', 'build--tools', { target: 'build--native', params: 'forward' }, { target: 'build--native', configuration: 'debug', params: 'forward' }, { target: 'build--native', configuration: 'release', params: 'forward' }] },
            'build--native': { ...remote, metadata: { ...remote.metadata, configurations: { release: { platforms: [OTHER] } } }, configurations: { debug: {}, release: {} } },
            'build--pack': remote,
            'build--tools': { executor: 'nx:noop', metadata: { platforms: [OTHER] } },
        };

        workspace.install(...packages).write({ ...files, 'one/project.json': Formatter.formatJson({ name: 'one', targets }), 'two/project.json': Formatter.formatJson({ name: 'two', targets }) });
        await workspace.run(execPath, [NX, 'run-many', '-t', 'build', '-p', 'one,two', '--', 'a,b', '--', 'two words', '', '--'], { env: { NX_ISOLATE_PLUGINS: 'false', CALLER_PLATFORM: process.platform, REMOTE_PLATFORMS: REMOTES.join(' '), NAVGAN_HAND_BACK: 'hand-back' } });

        workspace.commands({ 'run-on': String.raw`printf '<%s>' "$@"; printf '\n'` });
        const { stdout } = await workspace.run('sh', ['hand-back'], { env: { PATH: process.env['PATH'] } });

        expect(stdout.trimEnd().split('\n')).toStrictEqual([
            `<${ELSEWHERE}><nx><run-many><-t><build--native><-p><one,two><--><a,b><--><two words><><-->`,
            `<${ELSEWHERE}><nx><run-many><-t><build--native><-c><debug><-p><one,two><--><a,b><--><two words><><-->`,
            `<${OTHER}><nx><run-many><-t><build--native><-c><release><-p><one,two><--><a,b><--><two words><><-->`,
            `<${ELSEWHERE}><nx><run-many><-t><build--pack><-p><one,two>`,
            `<${OTHER}><nx><run-many><-t><build--tools><-p><one,two>`,
        ]);
    });

    it('sends each target of a project in one call, and runs every call before it ends with the status of a failed one', { concurrent: true }, async ({ workspace }) => {
        workspace.install(...packages).write(files);
        await workspace.run(execPath, [NX, 'run-many', '-t', 'check', '-p', 'far,pair.both'], { env: { NX_ISOLATE_PLUGINS: 'false', CALLER_PLATFORM: process.platform, REMOTE_PLATFORMS: ELSEWHERE, NAVGAN_HAND_BACK: 'hand-back' } });

        workspace.commands({ 'run-on': `shift 2; echo "$*"; case "$*" in *far*) exit 3 ;; esac` });
        const { stdout } = await workspace.run('sh', ['-c', 'sh hand-back; echo "status $?"'], { env: { PATH: process.env['PATH'] } });

        expect(stdout.trimEnd().split('\n')).toStrictEqual(['run-many -t check -p far', 'run-many -t check--native,check--shaders -p pair.both', 'status 3']);
    });
});
