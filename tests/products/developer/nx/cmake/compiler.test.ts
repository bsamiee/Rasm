import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { it, shimmed, type Workspace } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT = fileURLToPath(new URL('compiler.cmake', import.meta.resolve('@rasm/nx-cmake/package.json')));
const XCRUN = ['case "$*" in', '    "--show-sdk-build-version") echo 26A100 ;;', '    "--sdk "*/Held.sdk" --show-sdk-build-version") echo 25F70 ;;', '    "--sdk "*/Next.sdk" --show-sdk-build-version") echo 26C31 ;;', '    *) exit 64 ;;', 'esac'].join('\n');

// --- [OPERATIONS] ----------------------------------------------------------------------

const compiler = (release: string) => `echo 'fixture clang version ${release}'\necho "InstalledDir: $0"`;

const probe = (workspace: Workspace, ...lines: readonly string[]) => {
    const { status, stdout } = spawnSync(...workspace.write({ 'toolchain.cmake': lines.map((line) => `${line}\n`).join('') }).spawned('cmake', ['-DTOOLCHAIN=toolchain.cmake', '-P', SCRIPT], { encoding: 'utf-8' }));
    return { status, stdout };
};

const names = (folder: string, tool: string, language: string) => `set(CMAKE_${language}_COMPILER "${join(folder, tool)}")`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('compiler.cmake', () => {
    it('prints the first version line of every compiler a toolchain names, whichever its language and however its path is spelled', ({ workspace }) => {
        const folder = join(workspace.root, 'tool chain');
        shimmed(folder, { clang: compiler('23.1.0'), 'clang++': compiler('23.1.1'), swiftc: 'echo Swift version 6.4\necho Target: arm64' });

        const { status, stdout } = probe(workspace, 'set(CMAKE_HOST_APPLE OFF)', names(folder, 'clang', 'C'), names(folder, 'clang++', 'CXX'), names(folder, 'swiftc', 'Swift'), 'set(CMAKE_CXX_COMPILER_LAUNCHER ccache)');

        expect([status, stdout.split('\n').filter(Boolean)]).toStrictEqual([0, ['-- CMAKE_CXX_COMPILER fixture clang version 23.1.1', 'CMAKE_C_COMPILER fixture clang version 23.1.0', 'CMAKE_Swift_COMPILER Swift version 6.4']]);
    });

    it.for([
        { case: 'one release in another folder', folder: 'moved', release: '23.1.0', equal: true },
        { case: 'another release in the same folder', folder: 'held', release: '23.1.1', equal: false },
    ])('prints the same text ($equal) for $case, as no path joins a hash', ({ folder, release, equal }, { workspace }) => {
        const held = join(workspace.root, 'held');
        const other = join(workspace.root, folder);
        shimmed(held, { 'clang++': compiler('23.1.0') });
        const first = probe(workspace, 'set(CMAKE_HOST_APPLE OFF)', names(held, 'clang++', 'CXX'));
        shimmed(other, { 'clang++': compiler(release) });

        const next = probe(workspace, 'set(CMAKE_HOST_APPLE OFF)', names(other, 'clang++', 'CXX'));

        expect([first.status, next.status, next.stdout === first.stdout]).toStrictEqual([0, 0, equal]);
    });

    it.for([
        { case: 'no sysroot', sysroot: '', build: '26A100' },
        { case: 'a sysroot', sysroot: '/one/Held.sdk', build: '25F70' },
        { case: 'that sysroot of another install', sysroot: '/other/Held.sdk', build: '25F70' },
        { case: 'the sysroot of another SDK', sysroot: '/one/Next.sdk', build: '26C31' },
    ])('prints the build of the SDK a toolchain naming $case selects, its architectures, and its deployment target, and no path', ({ sysroot, build }, { workspace }) => {
        shimmed(join(workspace.root, 'bin'), { xcrun: XCRUN });

        const { status, stdout } = probe(workspace, 'set(CMAKE_HOST_APPLE ON)', `set(CMAKE_OSX_SYSROOT "${sysroot}")`, 'set(CMAKE_OSX_ARCHITECTURES arm64)', 'set(CMAKE_OSX_DEPLOYMENT_TARGET 27.0)');

        expect([status, stdout.split('\n').filter(Boolean)]).toStrictEqual([0, [`-- SDK build version ${build}`, 'CMAKE_OSX_ARCHITECTURES arm64', 'CMAKE_OSX_DEPLOYMENT_TARGET 27.0']]);
    });

    it('asks no SDK on a host other than macOS', ({ workspace }) => {
        shimmed(join(workspace.root, 'bin'), { xcrun: 'exit 64' });

        const { status, stdout } = probe(workspace, 'set(CMAKE_HOST_APPLE OFF)', 'set(CMAKE_OSX_DEPLOYMENT_TARGET 27.0)');

        expect([status, stdout.includes('27.0')]).toStrictEqual([0, false]);
    });

    it.for([
        { case: 'a compiler that fails', lines: (folder: string) => ['set(CMAKE_HOST_APPLE OFF)', names(folder, 'failing', 'CXX')] },
        { case: 'a compiler that is absent', lines: (folder: string) => ['set(CMAKE_HOST_APPLE OFF)', names(folder, 'absent', 'CXX')] },
        { case: 'an SDK xcrun does not find', lines: () => ['set(CMAKE_HOST_APPLE ON)', 'set(CMAKE_OSX_SYSROOT "/one/Absent.sdk")'] },
    ])('fails on $case, printing no release', ({ lines }, { workspace }) => {
        const folder = join(workspace.root, 'bin');
        shimmed(folder, { failing: 'exit 3', xcrun: XCRUN });

        const { status, stdout } = probe(workspace, ...lines(folder));

        expect([status, stdout]).toStrictEqual([1, '']);
    });
});
