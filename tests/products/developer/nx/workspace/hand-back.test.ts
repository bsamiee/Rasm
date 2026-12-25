import { execFileSync } from 'node:child_process';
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
const ELSEWHERE = NxWorkspace.Platform.literals.find((system) => system !== process.platform);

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
    nodes: () => (file) => ({ projects: { [dirname(file)]: { targets: [{ verb: 'check', platforms: [dirname(file) === 'far' ? ${Formatter.formatJson(ELSEWHERE)} : process.platform], target: { executor: ${Formatter.formatJson(`${NxWorkspace.library.name}:run`)}, options: { commands: [['true']] } } }] } } }),
});\n`;
const projects = Record.fromIterableWith(['near', 'far', 'reader', 'apart', 'aside'], (name) => [`${name}/project.json`, Formatter.formatJson({ name, ...(name === 'reader' && { implicitDependencies: ['far'] }) })]);

// --- [TESTS] ---------------------------------------------------------------------------

describe('a call handed back to the system of its caller', () => {
    it.for([
        { call: ['run-many', '-t', 'check'], selected: ['far', 'reader'] },
        { call: ['run-many', '-t', 'check', '--exclude=reader,near'], selected: ['far'] },
        { call: ['run-many', '-t', 'check', '--exclude', '!far'], selected: ['far'] },
        { call: ['run', 'far:check'], selected: ['far'] },
    ])('selects $selected of what $call named', { timeout: 120_000 }, ({ call, selected }, { workspace }) => {
        const commands = join(workspace.root, 'hand-back');
        workspace
            .install(import.meta.resolve('nx/package.json'), import.meta.resolve('@rasm/nx/package.json'), import.meta.resolve('@rasm/nx-workspace/package.json'))
            .write({ 'package.json': '{ "name": "repo", "private": true }', 'nx.json': Formatter.formatJson({ plugins: ['@rasm/nx-workspace', './systems.mjs'] }), 'systems.mjs': systems, 'hand-back': '', ...projects });
        execFileSync(...workspace.spawned(execPath, [NX, ...call], { encoding: 'utf-8', env: { CALLER_PLATFORM: ELSEWHERE, BOATPARTY_HAND_BACK: commands, NX_ISOLATE_PLUGINS: 'false' } }));

        workspace.commands({ npm: 'exit 0', nx: `exec '${execPath}' '${NX}' "$@" --graph=stdout` });
        const planned = execFileSync(...workspace.spawned('sh', [commands], { encoding: 'utf-8', env: { NX_ISOLATE_PLUGINS: 'false', PATH: process.env['PATH'] } }));

        const { tasks } = parseJson<{ readonly tasks: { readonly tasks: Record.ReadonlyRecord<string, { readonly target: { readonly project: string } }> } }>(planned);

        expect(
            Record.values(tasks.tasks)
                .map(({ target }) => target.project)
                .toSorted(),
        ).toStrictEqual(selected);
    });

    it.for([
        { packages: 'as the lock file states them', current: true, called: ['--config.verify-deps-before-run=error exec true'] },
        { packages: 'behind the lock file', current: false, called: ['--config.verify-deps-before-run=error exec true', 'install --frozen-lockfile'] },
    ])('has pnpm install only where the packages of the caller stand $packages: $current', { timeout: 120_000 }, ({ current, called }, { workspace }) => {
        const commands = join(workspace.root, 'hand-back');
        workspace
            .install(import.meta.resolve('nx/package.json'), import.meta.resolve('@rasm/nx/package.json'), import.meta.resolve('@rasm/nx-workspace/package.json'))
            .write({ 'package.json': '{ "name": "repo", "private": true }', 'pnpm-lock.yaml': "lockfileVersion: '9.0'\n\nimporters:\n\n  .: {}\n", 'node_modules/.modules.yaml': '', 'nx.json': Formatter.formatJson({ plugins: ['@rasm/nx-workspace', './systems.mjs'] }), 'systems.mjs': systems, 'hand-back': '', calls: '', ...projects });
        execFileSync(...workspace.spawned(execPath, [NX, 'run', 'far:check'], { encoding: 'utf-8', env: { CALLER_PLATFORM: ELSEWHERE, BOATPARTY_HAND_BACK: commands, NX_ISOLATE_PLUGINS: 'false' } }));

        workspace.commands({ pnpm: `echo "$*" >> calls; [ "$1" = install ] || exit ${current ? 0 : 1}`, nx: 'echo ran' });
        const printed = execFileSync(...workspace.spawned('sh', [commands], { encoding: 'utf-8', env: { PATH: process.env['PATH'] } }));

        expect({ called: readFileSync(join(workspace.root, 'calls'), 'utf-8').trimEnd().split('\n'), printed }).toStrictEqual({ called, printed: 'ran\n' });
    });
});
