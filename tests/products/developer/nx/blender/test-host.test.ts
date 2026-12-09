import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import blender from '@rasm/nx-blender';
import { testHost } from '@rasm/nx-blender/executors/test-host/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

vi.mock(import('node:process'), async (actual) => ({
    ...(await actual()),
    platform: 'darwin' as const,
    arch: 'arm64' as const,
}));

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN_MANIFEST = import.meta.resolve('@rasm/nx-blender/package.json');
const SETTINGS = { outputPath: '.artifacts/blender/{projectName}', testSupport: 'tests/support/blender', artifactsPath: '.artifacts/blender' };

const MANIFEST = (id: string, version: string, extra = '') => `schema_version = "1.0.0"\nid = "${id}"\nversion = "${version}"\n${extra}`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const packArchive = async (workspace: Workspace, archive: string, manifestText: string) => {
    const destination = join(workspace.root, archive);
    mkdirSync(dirname(destination), { recursive: true });
    const bytes = await Stream.fromIterable([Zip.file('blender_manifest.toml', new TextEncoder().encode(manifestText))]).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array, Effect.runPromise);
    writeFileSync(destination, bytes);
};

const setupSuite = async (workspace: Workspace) => {
    workspace.install(PLUGIN_MANIFEST).write({
        '.gitignore': 'node_modules\n.bin\n.artifacts\n',
        'libs/python/blender/uv.lock': 'version = 1\n',
        'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*", "../../../tests/products/apps/blender/*", "../../../tests/support/blender"]\n',
        'tests/support/blender/project.json': '{ "name": "rasm-blender-support" }',
        'tests/support/blender/pyproject.toml': '[project]\nname = "rasm-blender-support"\nversion = "0.1.0"\n',
        'tests/support/blender/installed.py': '',
        'products/apps/blender/darkroom/blender_manifest.toml': MANIFEST('darkroom', '1.2.3'),
        'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
        'tests/products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-tests"\nversion = "0.1.0"\n',
        'tests/products/apps/blender/darkroom/case_alpha.py': 'def run(addon, out): pass\n',
        'tests/products/apps/blender/darkroom/case_beta.py': 'def run(addon, out): pass\n',
    });
    await packArchive(workspace, '.artifacts/blender/rasm-darkroom/darkroom-1.2.3.zip', MANIFEST('darkroom', '1.2.3'));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender:test-host', () => {
    it('runs pytest via uv, verifies result.json and JUnit XML cases, and passes expected BLENDER_TEST_* env vars', async ({ workspace }) => {
        const dump = join(workspace.root, 'env.json');
        const uv = [
            'xml=""',
            'args="$*"',
            'while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; *) shift ;; esac; done',
            'mkdir -p "$BLENDER_TEST_ARTIFACTS/case_alpha" "$BLENDER_TEST_ARTIFACTS/case_beta"',
            'printf \'{"status":"passed"}\' > "$BLENDER_TEST_ARTIFACTS/case_alpha/result.json"',
            'printf \'{"status":"passed"}\' > "$BLENDER_TEST_ARTIFACTS/case_beta/result.json"',
            'cat > "$xml" <<\'XML\'',
            '<?xml version="1.0" encoding="utf-8"?>',
            '<testsuites><testsuite name="pytest" tests="2" skipped="0" failures="0" errors="0">',
            '<testcase classname="installed" name="test_case[case_alpha]"/>',
            '<testcase classname="installed" name="test_case[case_beta]"/>',
            '</testsuite></testsuites>',
            'XML',
            `printf '%s|%s|%s|%s|%s\\n' "$BLENDER_TEST_MODE" "$BLENDER_TEST_CONSUMER" "$BLENDER_BIN" "$BLENDER_TEST_ARCHIVE" "$args" > "${dump}"`,
        ].join('\n');
        await setupSuite(workspace);
        const graph = await workspace.graph(blender, SETTINGS);
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });

        const result = await workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' }, { blenderBin: '/opt/blender/bin/blender' });
        const [mode, consumer, bin, archive, args] = readFileSync(dump, 'utf-8').trim().split('|');

        expect(result).toStrictEqual({ success: true });
        expect([mode, consumer, bin, archive]).toStrictEqual(['case', '0', '/opt/blender/bin/blender', join(workspace.root, '.artifacts/blender/rasm-darkroom/darkroom-1.2.3.zip')]);
        expect(args).toContain('--package rasm-blender-support');
    });

    it('sets BLENDER_TEST_CONSUMER=1 for probe extensions and supports bare <testsuite> JUnit XML', async ({ workspace }) => {
        const dump = join(workspace.root, 'probe.txt');
        const uv = [
            'xml=""',
            'while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; *) shift ;; esac; done',
            'mkdir -p "$BLENDER_TEST_ARTIFACTS/ui_smoke"',
            'printf \'{"status":"passed"}\' > "$BLENDER_TEST_ARTIFACTS/ui_smoke/result.json"',
            'printf \'<testsuite tests="1" skipped="0" failures="0" errors="0"><testcase name="test_ui[ui_smoke]"/></testsuite>\' > "$xml"',
            `printf '%s|%s\\n' "$BLENDER_TEST_MODE" "$BLENDER_TEST_CONSUMER" > "${dump}"`,
        ].join('\n');
        workspace.install(PLUGIN_MANIFEST).write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\n',
            'libs/python/blender/uv.lock': 'version = 1\n',
            'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../tests/libs/python/blender/*", "../../../tests/support/blender"]\n',
            'tests/support/blender/project.json': '{ "name": "rasm-blender-support" }',
            'tests/support/blender/pyproject.toml': '[project]\nname = "rasm-blender-support"\nversion = "0.1.0"\n',
            'tests/support/blender/installed.py': '',
            'tests/libs/python/blender/extension/blender_manifest.toml': MANIFEST('probe_ext', '1.0.0'),
            'tests/libs/python/blender/extension/pyproject.toml': '[project]\nname = "probe-tests"\nversion = "0.1.0"\n',
            'tests/libs/python/blender/extension/case_basic.py': '',
            'tests/libs/python/blender/extension/ui_smoke.py': '',
        });
        await packArchive(workspace, '.artifacts/blender/probe-tests/probe_ext-1.0.0.zip', MANIFEST('probe_ext', '1.0.0'));
        const graph = await workspace.graph(blender, SETTINGS);
        Workspace.prependPath(join(workspace.root, '.bin'), { uv });

        await workspace.execute(testHost, { graph, project: 'probe-tests', target: 'test-host', configuration: 'ui' });

        expect(readFileSync(dump, 'utf-8').trim()).toBe('ui|1');
    });

    it('refuses build output holding an older version and ignores hidden temporary zip files', async ({ workspace }) => {
        workspace.install(PLUGIN_MANIFEST).write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\n',
            'libs/python/blender/uv.lock': 'version = 1\n',
            'libs/python/blender/pyproject.toml': '[tool.uv.workspace]\nmembers = ["../../../products/apps/blender/*", "../../../tests/products/apps/blender/*", "../../../tests/support/blender"]\n',
            'tests/support/blender/project.json': '{ "name": "rasm-blender-support" }',
            'tests/support/blender/pyproject.toml': '[project]\nname = "rasm-blender-support"\nversion = "0.1.0"\n',
            'products/apps/blender/darkroom/blender_manifest.toml': MANIFEST('darkroom', '1.2.3'),
            'products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom"\nversion = "0.1.0"\n',
            'tests/products/apps/blender/darkroom/pyproject.toml': '[project]\nname = "rasm-darkroom-tests"\nversion = "0.1.0"\n',
            'tests/products/apps/blender/darkroom/case_alpha.py': '',
            '.artifacts/blender/rasm-darkroom/.darkroom-1.2.3.zip': 'unfinished temporary archive',
        });
        await packArchive(workspace, '.artifacts/blender/rasm-darkroom/darkroom-1.2.2.zip', MANIFEST('darkroom', '1.2.2'));
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' })).rejects.toThrow('rasm-darkroom-tests:test-host: missing (built platform archive)');
    });

    it('refuses multiple matching archives for the same host platform', async ({ workspace }) => {
        await setupSuite(workspace);
        await packArchive(workspace, '.artifacts/blender/rasm-darkroom/darkroom-1.2.3-macos_arm64.zip', MANIFEST('darkroom', '1.2.3', 'platforms = ["macos-arm64"]\n'));
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' })).rejects.toThrow(/^rasm-darkroom-tests:test-host: ambiguous \(.*darkroom-1\.2\.3\.zip/u);
    });

    it.for([
        {
            reason: 'missing result.json',
            script: 'xml=""; while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; *) shift ;; esac; done; printf \'<testsuite tests="2" skipped="0" failures="0" errors="0"><testcase name="t[case_alpha]"/><testcase name="t[case_beta]"/></testsuite>\' > "$xml"',
            pattern: /^rasm-darkroom-tests:test-host: missing \(.*result\.json\)$/u,
        },
        {
            reason: 'missing pytest.xml',
            script: 'mkdir -p "$BLENDER_TEST_ARTIFACTS/case_alpha"; printf \'{}\' > "$BLENDER_TEST_ARTIFACTS/case_alpha/result.json"',
            pattern: /^rasm-darkroom-tests:test-host: missing \(.*pytest\.xml\)$/u,
        },
        {
            reason: 'skipped case in JUnit XML',
            script: 'xml=""; while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; *) shift ;; esac; done; mkdir -p "$BLENDER_TEST_ARTIFACTS/case_alpha"; printf \'{}\' > "$BLENDER_TEST_ARTIFACTS/case_alpha/result.json"; printf \'<testsuite tests="2" skipped="1" failures="0" errors="0"><testcase name="t[case_alpha]"/><testcase name="t[case_beta]"/></testsuite>\' > "$xml"',
            pattern: /pytest\.xml: refused \(skipped=1 failures=0 errors=0\)$/u,
        },
        {
            reason: 'missing case in JUnit XML',
            script: 'xml=""; while [ $# -gt 0 ]; do case "$1" in --junitxml) xml="$2"; shift 2 ;; *) shift ;; esac; done; mkdir -p "$BLENDER_TEST_ARTIFACTS/case_alpha"; printf \'{}\' > "$BLENDER_TEST_ARTIFACTS/case_alpha/result.json"; printf \'<testsuite tests="1" skipped="0" failures="0" errors="0"><testcase name="t[case_alpha]"/></testsuite>\' > "$xml"',
            pattern: /pytest\.xml: mismatch \(expected case_alpha, case_beta, actual case_alpha\)$/u,
        },
    ])('refuses run with $reason', async ({ script, pattern }, { workspace }) => {
        await setupSuite(workspace);
        const graph = await workspace.graph(blender, SETTINGS);
        Workspace.prependPath(join(workspace.root, '.bin'), { uv: script });

        await expect(workspace.execute(testHost, { graph, project: 'rasm-darkroom-tests', target: 'test-host' })).rejects.toThrow(pattern);
    });
});
