import { execFileSync } from 'node:child_process';
import { join, posix } from 'node:path';
import { stringify } from '@decimalturn/toml-patch';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PROJECT = { version: '0.1.0', 'requires-python': '>=3.13' };

// --- [TYPES] ---------------------------------------------------------------------------

type Files = Record.ReadonlyRecord<string, string | object | null>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const write = (workspace: Workspace, files: Files) => workspace.write(Record.map(files, (text) => (text === null || typeof text === 'string' ? text : stringify(text))));

const lock = (workspace: Workspace, files: Files, folder = '.') => {
    execFileSync(...write(workspace, files).spawned('uv', ['lock', '--quiet'], { cwd: join(workspace.root, folder) }));
};

const manifests = (backend: object) => ({
    member: (path: string, { project: { name = posix.basename(path), ...project } = {}, ...table }: { readonly project?: { readonly name?: string; readonly [field: string]: unknown }; readonly tool?: object; readonly 'dependency-groups'?: object } = {}, source = '') => ({
        [posix.join(path, 'pyproject.toml')]: { project: { name, ...PROJECT, ...project }, ...table, 'build-system': backend },
        [posix.join(path, 'src', name.replaceAll('-', '_'), '__init__.py')]: source,
    }),
    root: (groups: Record.ReadonlyRecord<string, readonly unknown[]> = {}, { sources = [], uv = {}, tool = {} }: { readonly sources?: readonly string[]; readonly uv?: object; readonly tool?: object } = {}) => ({
        'pyproject.toml': { project: { name: 'uv-tutorial', ...PROJECT }, 'dependency-groups': groups, tool: { ...tool, uv: { workspace: { members: ['proj/*'] }, sources: Record.fromEntries(sources.map((name) => [name, { workspace: true }] as const)), ...uv } } },
    }),
});

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend('backend', { scope: 'file' }, () => ({ requires: [`uv_build==${execFileSync('uv', ['self', 'version', '--short', '--color', 'never'], { encoding: 'utf-8' }).trim()}`], 'build-backend': 'uv_build' }))
    .extend('manifests', { scope: 'file' }, ({ backend }) => manifests(backend))
    .extend('lockFiles', { scope: 'file' }, () => lock)
    .extend(
        'write',
        ({ workspace }) =>
            (files: Files) =>
                write(workspace, files),
    )
    .extend('lock', ({ workspace }) => (files: Files, folder?: string) => {
        lock(workspace, files, folder);
    })
    .extend('member', ({ manifests: { member } }) => member)
    .extend('root', ({ manifests: { root } }) => root);

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
