import CppVersionActions from '@rasm/nx-cpp/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const manifested = Workspace.manifest(CppVersionActions, { name: 'kit', type: 'lib', data: { root: 'packages/kit' } }, 'CMakeLists.txt');

// --- [TESTS] ---------------------------------------------------------------------------

describe('project(VERSION) in CMakeLists.txt', () => {
    it.for([
        { case: 'a call over several lines after another command taking VERSION', stating: (version: string) => `cmake_minimum_required(VERSION 4.5)\nproject(kit\n    VERSION ${version}\n    LANGUAGES CXX) # the library\n` },
        { case: 'a bracket argument after one holding a project() call and shorter closing brackets', stating: (version: string) => `message([==[\n]=]\n) project(decoy VERSION 9.9.9)\n]==])\nPROJECT(kit VERSION [=[\n${version}]=])` },
        { case: 'a file with a byte order mark, tabs, and CRLF line endings', stating: (version: string) => `\uFEFFproject(kit\r\n\tVERSION ${version}\r\n\tLANGUAGES CXX)\r\n` },
        { case: 'a quoted argument after comments naming VERSION', stating: (version: string) => `project(kit # VERSION 9.9.9 was the old line\n    #[[ VERSION 5.5.5 ]]\n    VERSION "${version}"\n    LANGUAGES CXX)\n` },
    ])('rewrites the VERSION argument alone and reads it back in $case', async ({ stating }) => {
        const { file, update } = await manifested(stating('3.12.7'));
        const version = '10.2.0';

        await expect(update(version)).resolves.toStrictEqual([stating(version), { currentVersion: '10.2.0', manifestPath: file }]);
    });

    it.for([
        { case: 'a project() call stating no VERSION', text: 'project(kit LANGUAGES CXX)\n', version: '1.1.0', refusal: /missing \(VERSION in a project\(\) call\)/v },
        { case: 'a prerelease, which project(VERSION) cannot state', text: 'project(kit VERSION 1.0.0 LANGUAGES CXX)\n', version: '1.1.0-rc.1', refusal: /expected major\.minor\.patch, actual 1\.1\.0-rc\.1/v },
    ])('refuses $case and leaves the file as it was', async ({ text, version, refusal }) => {
        const { tree, file, actions } = await manifested(text);

        await expect(actions.updateProjectVersion(tree, version)).rejects.toThrow(refusal);
        expect(tree.read(file, 'utf-8')).toBe(text);
    });
});
