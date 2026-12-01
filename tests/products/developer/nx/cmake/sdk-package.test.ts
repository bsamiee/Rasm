import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { it, type Workspace } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

interface Consumer {
    readonly find?: string;
    readonly minimum?: string;
    readonly report?: readonly string[];
    readonly set?: Readonly<Record<string, string>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGE = join(import.meta.dirname, '../../../../../.config/cmake');
const LIBRARIES = ['RhCore', 'OpenNURBS', 'RhMaterialEditor'];
const SDK = {
    'sdk/Version.h': '#define VERSION_MAJOR 9\n#define VERSION_WITH_PERIODS 9.1.26315.13001\n',
    'sdk/inc/rhinoSdk.h': '#pragma once\n',
    'sdk/lib/RhCore.tbd': '',
    'sdk/lib/OpenNURBS.tbd': '',
    'sdk/lib/RhMaterialEditor.tbd': '',
    'sdk/XCConfig/Base.xcconfig': 'CLANG_ENABLE_OBJC_ARC = YES\nOTHER_CFLAGS = $(inherited) -Wno-shadow -fvisibility=hidden\nGCC_VERSION = held\n',
    'sdk/XCConfig/Debug.xcconfig': 'GCC_PREPROCESSOR_DEFINITIONS = $(inherited) RHINO_DEBUG=1\n',
    'sdk/XCConfig/Release.xcconfig': 'GCC_PREPROCESSOR_DEFINITIONS = $(inherited) RHINO_RELEASE=1\n',
};
const FOUND = ['found', '9.1.26315.13001'];
const MISSING = ['missing', ''];

// --- [OPERATIONS] ----------------------------------------------------------------------

const configure = (workspace: Workspace, { find = 'find_package(rhino_sdk_cpp CONFIG)', minimum = '4.5', report = [], set = { RHINO_SDK_CPP_ROOT: join(workspace.root, 'sdk') } }: Consumer = {}) => {
    const lines = [`cmake_minimum_required(VERSION ${minimum})`, 'project(consumer LANGUAGES NONE)', find, 'if(rhino_sdk_cpp_FOUND)', `    set(answer "found\\n\${rhino_sdk_cpp_VERSION}")`, 'else()', '    set(answer "missing\\n")', 'endif()', ...report, `file(WRITE "\${CMAKE_BINARY_DIR}/answer" "\${answer}")`];
    workspace.write({ 'consumer/CMakeLists.txt': lines.map((line) => `${line}\n`).join('') });
    spawnSync(...workspace.spawned('cmake', ['-G', 'Ninja', '-S', 'consumer', '-B', 'build', `-Drhino_sdk_cpp_DIR=${PACKAGE}`], { encoding: 'utf-8' }, set));
    const answer = join(workspace.root, 'build/answer');
    return existsSync(answer) ? readFileSync(answer, 'utf-8').split('\n') : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('rhino_sdk_cpp config package', () => {
    it.for([
        { request: '', answer: FOUND },
        { request: '9', answer: FOUND },
        { request: '9.1', answer: FOUND },
        { request: '9.1.26315.13001', answer: FOUND },
        { request: '9.1.26315.13002', answer: MISSING },
        { request: '9.2', answer: MISSING },
        { request: '10', answer: MISSING },
        { request: '9.1.26315.13001 EXACT', answer: FOUND },
        { request: '9.1.26315.13000 EXACT', answer: MISSING },
        { request: '9.0...9.5', answer: FOUND },
        { request: '9.2...9.5', answer: MISSING },
        { request: '8.0...9.0', answer: MISSING },
        { request: '9.0...<9.1.26315.13001', answer: MISSING },
        { request: '9.0...9.1.26315.13001', answer: FOUND },
    ])('answers a request of version "$request" with $answer from the version Version.h states', ({ request, answer }, { workspace }) => {
        expect(configure(workspace.write(SDK), { find: `find_package(rhino_sdk_cpp ${request} CONFIG)` })).toStrictEqual(answer);
    });

    it.for(Object.keys(SDK).map((file) => ({ file })))('answers missing where the SDK lacks $file', ({ file }, { workspace }) => {
        expect(configure(workspace.write(SDK).remove(file))).toStrictEqual(MISSING);
    });

    it.for([
        { case: 'names no folder', set: { RHINO_SDK_CPP_ROOT: '' } },
        { case: 'names a folder holding none', set: { RHINO_SDK_CPP_ROOT: '/absent' } },
    ])('reads RHINO_SDK_CPP_ROOT alone, missing where it $case, whatever SDK the search paths of a consumer hold', ({ set }, { workspace }) => {
        const find = `list(APPEND CMAKE_PREFIX_PATH "${join(workspace.root, 'sdk')}")\nset(CMAKE_INCLUDE_PATH "${join(workspace.root, 'sdk')}")\nfind_package(rhino_sdk_cpp CONFIG)`;

        expect(configure(workspace.write(SDK), { find, set })).toStrictEqual(MISSING);
    });

    it('adds an imported target for each library, RhMaterialEditor linking RhCore and RhCore linking OpenNURBS', ({ workspace }) => {
        const report = LIBRARIES.map((library) => `get_target_property(links rhino_sdk_cpp::${library} INTERFACE_LINK_LIBRARIES)\nget_target_property(implib rhino_sdk_cpp::${library} IMPORTED_IMPLIB)\ncmake_path(GET implib FILENAME implib)\nstring(APPEND answer "\\n${library} \${implib} \${links}")`);

        expect(configure(workspace.write(SDK), { report })).toStrictEqual([...FOUND, 'RhCore RhCore.tbd rhino_sdk_cpp::OpenNURBS', 'OpenNURBS OpenNURBS.tbd links-NOTFOUND', 'RhMaterialEditor RhMaterialEditor.tbd rhino_sdk_cpp::RhCore']);
    });

    it('gives a unit the defines of both configurations and the flags of the base settings, no inherited placeholder and no warning flag', ({ workspace }) => {
        const report = ['get_target_property(defines rhino_sdk_cpp::RhCore INTERFACE_COMPILE_DEFINITIONS)', 'get_target_property(options rhino_sdk_cpp::RhCore INTERFACE_COMPILE_OPTIONS)', `string(APPEND answer "\\n\${defines} \${options}")`];

        const settings = configure(workspace.write(SDK), { report }).at(2) ?? '';
        expect(['RHINO_DEBUG=1', 'RHINO_RELEASE=1', '-fvisibility=hidden', '$(inherited)', '-Wno-shadow', 'GCC_VERSION'].map((text) => settings.includes(text))).toStrictEqual([true, true, true, false, false, false]);
    });

    it.for(['4.5', '3.10'])('answers a consumer of policy version %s twice, leaving no scratch name in its scope', (minimum, { workspace }) => {
        const report = ['find_package(rhino_sdk_cpp CONFIG REQUIRED)', 'foreach(scratch IN ITEMS library settings rows row header)', '    if(DEFINED ${scratch})', `        string(APPEND answer "\\n\${scratch}")`, '    endif()', 'endforeach()'];

        expect(configure(workspace.write(SDK), { minimum, report })).toStrictEqual(FOUND);
    });

    it.for(['header', 'library', 'settings', 'rows', 'row'])('reads nothing from a variable %s its consumer holds', (name, { workspace }) => {
        const find = `set(${name} "${join(workspace.root, 'consumer/CMakeLists.txt')}")\nfind_package(rhino_sdk_cpp 9.1 CONFIG)`;

        expect(configure(workspace.write(SDK), { find, report: [`string(APPEND answer "\\n\${${name}}")`] })).toStrictEqual([...FOUND, join(workspace.root, 'consumer/CMakeLists.txt')]);
    });

    it('watches Version.h and each settings file, so a change configures a consumer again', ({ workspace }) => {
        const report = ['get_property(watched DIRECTORY PROPERTY CMAKE_CONFIGURE_DEPENDS)', 'foreach(file IN LISTS watched)', `    cmake_path(GET file FILENAME name)`, `    string(APPEND answer "\\n\${name}")`, 'endforeach()'];

        expect(configure(workspace.write(SDK), { report }).slice(2).toSorted()).toStrictEqual(['Base.xcconfig', 'Debug.xcconfig', 'Release.xcconfig', 'Version.h']);
    });
});
