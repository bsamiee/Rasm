import { homedir } from 'node:os';
import { join } from 'node:path';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Option, Schema } from 'effect';
import { describe, expect, it, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('NxWorkspace.isContained', () => {
    it.for([
        { path: '', contained: true },
        { path: 'a/b', contained: true },
        { path: '..cache', contained: true },
        { path: '..', contained: false },
        { path: '../a', contained: false },
        { path: String.raw`..\a`, contained: false },
        { path: '/abs', contained: false },
        { path: String.raw`C:\abs`, contained: false },
        { path: 'C:relative', contained: false },
        { path: String.raw`\\server\share`, contained: false },
        { path: 'a/../../escape', contained: false },
    ])('reads $path as inside the workspace ($contained)', ({ path, contained }) => {
        expect(NxWorkspace.isContained(path)).toBe(contained);
    });
});

describe('NxWorkspace.ancestors', () => {
    it.for([
        { path: 'a/b/c', ancestors: ['a/b', 'a', '.'] },
        { path: 'a\\b\\c\\', ancestors: ['a/b', 'a', '.'] },
        { path: './a/', ancestors: ['.'] },
        { path: '.', ancestors: [] },
    ])('lists $ancestors above $path', ({ path, ancestors }) => {
        expect(NxWorkspace.ancestors(path)).toStrictEqual(ancestors);
    });
});

describe('NxWorkspace.normalizeRoot', () => {
    it.for([
        { root: 'apps/web/', normalized: 'apps/web' },
        { root: './apps//web', normalized: 'apps/web' },
        { root: String.raw`apps\web`, normalized: 'apps/web' },
        { root: 'apps/web/..', normalized: 'apps' },
        { root: '', normalized: '.' },
        { root: './', normalized: '.' },
    ])('normalizes $root to $normalized', ({ root, normalized }) => {
        expect(NxWorkspace.normalizeRoot(root)).toBe(normalized);
    });
});

describe('NxWorkspace.userCache', () => {
    it.for([
        { stated: '/caches', cache: '/caches' },
        { stated: '', cache: join(homedir(), '.cache') },
        { stated: undefined, cache: join(homedir(), '.cache') },
    ])('reads $cache where XDG_CACHE_HOME is $stated', async ({ stated, cache }) => {
        vi.stubEnv('XDG_CACHE_HOME', stated);

        await expect(Runtime(NxWorkspace.userCache)).resolves.toBe(cache);
    });
});

describe('NxWorkspace.platform', () => {
    it.for([
        { system: 'macOS', platform: 'darwin' },
        { system: 'iOS', platform: 'darwin' },
        { system: 'MacCatalyst', platform: 'darwin' },
        { system: 'Linux', platform: 'linux' },
        { system: 'Windows', platform: 'win32' },
        { system: 'FreeBSD', platform: undefined },
        { system: '', platform: undefined },
    ])('reads $system as $platform', ({ system, platform }) => {
        expect(NxWorkspace.platform(system)).toStrictEqual(Option.fromUndefinedOr(platform));
    });
});

describe('NxWorkspace.editJson', () => {
    it.for([
        { case: 'tab indentation', text: '{\n\t"a": 1\n}\n', edits: [[['b'], 2]], edited: '{\n\t"a": 1,\n\t"b": 2\n}\n' },
        { case: 'two-space indentation and a nested key', text: '{\n  "a": 1\n}\n', edits: [[['b', 'c'], true]], edited: '{\n  "a": 1,\n  "b": {\n    "c": true\n  }\n}\n' },
        { case: 'four-space indentation and CRLF endings', text: '{\r\n    "a": 1\r\n}\r\n', edits: [[['b'], 2]], edited: '{\r\n    "a": 1,\r\n    "b": 2\r\n}\r\n' },
        { case: 'a removal', text: '{\n  "a": 1,\n  "b": 2\n}\n', edits: [[['a'], undefined]], edited: '{\n  "b": 2\n}\n' },
        { case: 'a change of a value in place', text: '{\n  "version": "1.0.0", // pinned\n  "name": "x"\n}\n', edits: [[['version'], '1.1.0']], edited: '{\n  "version": "1.1.0", // pinned\n  "name": "x"\n}\n' },
        {
            case: 'two edits in turn',
            text: '{\n  "a": 1\n}\n',
            edits: [
                [['a'], 2],
                [['b'], 3],
            ],
            edited: '{\n  "a": 2,\n  "b": 3\n}\n',
        },
    ] as const)('keeps the layout of the text through $case', ({ text, edits, edited }) => {
        expect(
            NxWorkspace.editJson(
                text,
                edits.map(([path, value]) => [[...path], value] as const),
            ),
        ).toBe(edited);
    });
});

describe('NxWorkspace.decodeFile', () => {
    const { it: test } = Workspace;

    test.for([
        { case: 'unparsable text', text: '{ "name": ' },
        { case: 'a value its schema refuses', text: '{ "name": "" }' },
    ])('refuses $case, naming the file', async ({ text }, { workspace }) => {
        workspace.write({ 'pkg/manifest.json': text });

        await expect(Runtime(NxWorkspace.decodeFile(Manifest, 'pkg/manifest.json', { root: workspace.root }))).rejects.toMatchObject({ reason: { _tag: 'Undecodable', files: ['pkg/manifest.json'] } });
    });

    test('distinguishes a missing optional file, a valid one, and an invalid one', async ({ workspace }) => {
        workspace.write({ 'pkg/manifest.json': '{ "name": "pkg" }', 'pkg/malformed.json': '{ "name": 17 }' });
        const read = (file: string) => Runtime(NxWorkspace.decodeOptionalFile(Manifest, file, { root: workspace.root }));

        await expect(Promise.all([read('pkg/manifest.json'), read('pkg/absent.json')])).resolves.toStrictEqual([Option.some({ name: 'pkg' }), Option.none()]);
        await expect(read('pkg/malformed.json')).rejects.toMatchObject({ reason: { _tag: 'Undecodable', files: ['pkg/malformed.json'] } });
    });
});
