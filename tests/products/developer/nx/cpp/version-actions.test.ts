import { assert, describe, expect, it } from '@effect/vitest';
import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import CppVersionActions from '@rasm/nx-cpp/version-actions';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'packages/my-lib/CMakeLists.txt';
const graph: ProjectGraph = { nodes: { 'my-lib': { name: 'my-lib', type: 'lib', data: { root: 'packages/my-lib' } } }, dependencies: {} };

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifested = async (text: string) => {
    const tree = createTreeWithEmptyWorkspace();
    tree.write(MANIFEST, text);
    return { tree, actions: await Workspace.versionActions(CppVersionActions, { tree, graph, project: 'my-lib' }) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('project(VERSION) in CMakeLists.txt', () => {
    const propTree = createTreeWithEmptyWorkspace();
    propTree.write(MANIFEST, 'cmake_minimum_required(VERSION 4.5)\nproject(my_lib VERSION 0.0.1 LANGUAGES CXX)\n');
    const initialized = Workspace.versionActions(CppVersionActions, { tree: propTree, graph, project: 'my-lib' });

    it.for([
        {
            case: 'multi-line call after another command taking VERSION',
            text: 'cmake_minimum_required(VERSION 4.5)\nproject(my_lib\n    VERSION 1.0.0\n    LANGUAGES CXX) # the library\n',
            written: 'cmake_minimum_required(VERSION 4.5)\nproject(my_lib\n    VERSION 1.1.0\n    LANGUAGES CXX) # the library\n',
        },
        { case: 'tabs and CRLF line endings', text: 'project(my_lib\r\n\tVERSION 1.0.0\r\n\tLANGUAGES CXX)\r\n', written: 'project(my_lib\r\n\tVERSION 1.1.0\r\n\tLANGUAGES CXX)\r\n' },
        {
            case: 'quoted argument after comments naming VERSION',
            text: 'project(my_lib # VERSION 9.9.9 was the old line\n    #[[ VERSION 5.5.5 ]]\n    VERSION "1.0.0"\n    LANGUAGES CXX)\n',
            written: 'project(my_lib # VERSION 9.9.9 was the old line\n    #[[ VERSION 5.5.5 ]]\n    VERSION "1.1.0"\n    LANGUAGES CXX)\n',
        },
    ])('rewrites VERSION argument only in $case', async ({ text, written }) => {
        const { tree, actions } = await manifested(text);

        await actions.updateProjectVersion(tree, '1.1.0');

        expect(tree.read(MANIFEST, 'utf-8')).toBe(written);
    });

    it.for([
        { case: 'project() call stating no VERSION', text: 'project(my_lib LANGUAGES CXX)\n', version: '1.1.0', refusal: `${MANIFEST}: no VERSION in a project() call` },
        { case: 'prerelease version project(VERSION) cannot state', text: 'project(my_lib VERSION 1.0.0 LANGUAGES CXX)\n', version: '1.1.0-rc.1', refusal: `${MANIFEST}: project(VERSION) takes major.minor.patch only, not 1.1.0-rc.1` },
    ])('refuses $case, leaving manifest unchanged', async ({ text, version, refusal }) => {
        const { tree, actions } = await manifested(text);

        await expect(actions.updateProjectVersion(tree, version)).rejects.toThrow(refusal);
        expect(tree.read(MANIFEST, 'utf-8')).toBe(text);
    });

    it('returns null from readCurrentVersionFromRegistry because CMake projects publish to no registry', async () => {
        const { tree, actions } = await manifested('project(my_lib VERSION 1.0.0 LANGUAGES CXX)\n');

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toBeNull();
    });

    it.effect.prop(
        'writes any major.minor.patch version into project(VERSION) after another command taking VERSION and reads that version back',
        [Schema.Natural, Schema.Natural, Schema.Natural],
        Effect.fnUntraced(function* (parts) {
            const version = parts.join('.');
            propTree.write(MANIFEST, 'cmake_minimum_required(VERSION 4.5)\nproject(my_lib VERSION 0.0.1 LANGUAGES CXX)\n');
            const actions = yield* Effect.promise(() => initialized);

            yield* Effect.promise(() => actions.updateProjectVersion(propTree, version));

            assert.deepStrictEqual([propTree.read(MANIFEST, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(propTree))], [`cmake_minimum_required(VERSION 4.5)\nproject(my_lib VERSION ${version} LANGUAGES CXX)\n`, { currentVersion: version, manifestPath: MANIFEST }]);
        }),
        { arbitrary: { seed: 42_006 } },
    );
});
