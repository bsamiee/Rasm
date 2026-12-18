import { execFileSync } from 'node:child_process';
import { mkdirSync } from 'node:fs';
import { join, posix } from 'node:path';
import { stringify } from '@decimalturn/toml-patch';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BACKEND = { requires: [`uv_build==${execFileSync('uv', ['self', 'version', '--short', '--color', 'never'], { encoding: 'utf-8' }).trim()}`], 'build-backend': 'uv_build' };
const PROJECT = { version: '0.1.0', 'requires-python': '>=3.13' };

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it
    .extend('temporary', { auto: true }, ({ workspace }) => {
        const folder = join(workspace.root, 'tmp', 'temporary');
        mkdirSync(folder, { recursive: true });
        vi.stubEnv('TMPDIR', folder);
        return folder;
    })
    .extend(
        'write',
        ({ workspace }) =>
            (files: Record.ReadonlyRecord<string, string | object | null>) =>
                workspace.write(Record.map(files, (text) => (text === null || typeof text === 'string' ? text : stringify(text)))),
    )
    .extend('lock', ({ workspace, write }) => (files: Parameters<typeof write>[0], folder = '.') => {
        execFileSync(...write(files).spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));
    })
    .extend('member', () => (path: string, { project: { name = posix.basename(path), ...project } = {}, ...table }: { readonly project?: { readonly name?: string; readonly [field: string]: unknown }; readonly tool?: object; readonly 'dependency-groups'?: object } = {}, source = '') => ({
        [posix.join(path, 'pyproject.toml')]: { project: { name, ...PROJECT, ...project }, ...table, 'build-system': BACKEND },
        [posix.join(path, 'src', name.replaceAll('-', '_'), '__init__.py')]: source,
    }))
    .extend('root', () => (groups: Record.ReadonlyRecord<string, readonly unknown[]> = {}, { sources = [], uv = {}, tool = {} }: { readonly sources?: readonly string[]; readonly uv?: object; readonly tool?: object } = {}) => ({
        'pyproject.toml': { project: { name: 'uv-tutorial', ...PROJECT }, 'dependency-groups': groups, tool: { ...tool, uv: { workspace: { members: ['proj/*'] }, sources: Record.fromEntries(sources.map((name) => [name, { workspace: true }] as const)), ...uv } } },
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
