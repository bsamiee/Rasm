import type { ProjectGraph } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import CppVersionActions from '@rasm/nx-cpp/version-actions';
import { Workspace } from '@rasm/testing/nx/workspace';
import { describe, expect, it } from 'vitest';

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
    it.for([
        {
            case: 'multi-line call after another command taking VERSION',
            text: 'cmake_minimum_required(VERSION 4.5)\nproject(my_lib\n    VERSION 1.0.0\n    LANGUAGES CXX) # the library\n',
            written: 'cmake_minimum_required(VERSION 4.5)\nproject(my_lib\n    VERSION 1.1.0\n    LANGUAGES CXX) # the library\n',
        },
        {
            case: 'bracket arguments containing command-looking text and shorter closing brackets',
            text: 'message([==[\n]=]\n) project(decoy VERSION 9.9.9)\n]==])\nPROJECT(my_lib VERSION [=[\n1.0.0]=])',
            written: 'message([==[\n]=]\n) project(decoy VERSION 9.9.9)\n]==])\nPROJECT(my_lib VERSION [=[\n1.1.0]=])',
        },
        { case: 'a UTF-8 marker, tabs, and CRLF line endings', text: '\uFEFFproject(my_lib\r\n\tVERSION 1.0.0\r\n\tLANGUAGES CXX)\r\n', written: '\uFEFFproject(my_lib\r\n\tVERSION 1.1.0\r\n\tLANGUAGES CXX)\r\n' },
        {
            case: 'quoted argument after comments naming VERSION',
            text: 'project(my_lib # VERSION 9.9.9 was the old line\n    #[[ VERSION 5.5.5 ]]\n    VERSION "1.0.0"\n    LANGUAGES CXX)\n',
            written: 'project(my_lib # VERSION 9.9.9 was the old line\n    #[[ VERSION 5.5.5 ]]\n    VERSION "1.1.0"\n    LANGUAGES CXX)\n',
        },
    ])('rewrites VERSION argument only and reads it back in $case', async ({ text, written }) => {
        const { tree, actions } = await manifested(text);

        await actions.updateProjectVersion(tree, '1.1.0');

        expect([tree.read(MANIFEST, 'utf-8'), await actions.readCurrentVersionFromSourceManifest(tree)]).toStrictEqual([written, { currentVersion: '1.1.0', manifestPath: MANIFEST }]);
    });

    it.for([
        { case: 'project() call stating no VERSION', text: 'project(my_lib LANGUAGES CXX)\n', version: '1.1.0', refusal: `${MANIFEST}: no VERSION in a project() call` },
        { case: 'prerelease version project(VERSION) cannot state', text: 'project(my_lib VERSION 1.0.0 LANGUAGES CXX)\n', version: '1.1.0-rc.1', refusal: `${MANIFEST}: mismatch (field version, expected major.minor.patch, actual 1.1.0-rc.1)` },
    ])('refuses $case, leaving manifest unchanged', async ({ text, version, refusal }) => {
        const { tree, actions } = await manifested(text);

        await expect(actions.updateProjectVersion(tree, version)).rejects.toThrow(refusal);
        expect(tree.read(MANIFEST, 'utf-8')).toBe(text);
    });
});
