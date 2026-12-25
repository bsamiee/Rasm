import { NxRuntime } from '@rasm/nx/runtime';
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

describe('NxWorkspace.cacheRoot', () => {
    it.for([
        { source: 'the folder its settings name over the one CACHE_DIR names', variable: '/shared', settings: { cacheDirectory: '.cache/named' }, root: '.cache/named' },
        { source: 'the folder CACHE_DIR names', variable: '.cache/builds', settings: {}, root: '.cache/builds' },
        { source: 'a folder CACHE_DIR names outside the workspace', variable: '/shared', settings: { hostChannels: {} }, root: '../shared' },
        { source: '.cache where neither names one', variable: undefined, settings: {}, root: '.cache' },
    ])('takes $source', ({ variable, settings, root }) => {
        vi.stubEnv('CACHE_DIR', variable);

        expect(NxWorkspace.cacheRoot('/workspace', { pluginsConfig: { '@rasm/nx': settings } })).toBe(root);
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
        { case: 'unparsable text', text: '{ "name": ', reason: /JSON/v },
        { case: 'a value its schema refuses', text: '{ "name": "" }', reason: /length of at least 1.*at \["name"\]/sv },
    ])('refuses $case, naming the file once and the reason', async ({ text, reason }, { workspace }) => {
        const detail: unknown = expect.stringMatching(reason);
        workspace.write({ 'pkg/manifest.json': text });

        await expect(NxRuntime(NxWorkspace.decodeFile(Manifest, 'pkg/manifest.json', { root: workspace.root }))).rejects.toMatchObject({ subject: 'pkg/manifest.json', reason: { _tag: 'Undecodable', detail } });
    });

    test('distinguishes a missing optional file, a valid one, and an invalid one', async ({ workspace }) => {
        workspace.write({ 'pkg/manifest.json': '{ "name": "pkg" }', 'pkg/malformed.json': '{ "name": 17 }' });
        const read = (file: string) => NxRuntime(NxWorkspace.decodeOptionalFile(Manifest, file, { root: workspace.root }));

        await expect(Promise.all([read('pkg/manifest.json'), read('pkg/absent.json')])).resolves.toStrictEqual([Option.some({ name: 'pkg' }), Option.none()]);
        await expect(read('pkg/malformed.json')).rejects.toMatchObject({ subject: 'pkg/malformed.json', reason: { _tag: 'Undecodable' } });
    });
});
