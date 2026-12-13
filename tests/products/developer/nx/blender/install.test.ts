import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import blender from '@rasm/nx-blender';
import { install } from '@rasm/nx-blender/executors/install/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, type Record, Schema, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN_MANIFEST = import.meta.resolve('@rasm/nx-blender/package.json');
const SETTINGS = { outputPath: '.artifacts/blender/{projectName}' };
const SYSTEMS: Record.ReadonlyRecord<string, string> = { darwin: 'macos', win32: 'windows' };
const HOST = `${SYSTEMS[platform] ?? platform}-${arch}`;
const FOREIGN = HOST === 'linux-x64' ? 'macos-arm64' : 'linux-x64';
const JsonString = Schema.encodeSync(Schema.fromJsonString(Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const packArchive = async (workspace: Workspace, archive: string, manifestText: string) => {
    const destination = join(workspace.root, archive);
    mkdirSync(dirname(destination), { recursive: true });
    const bytes = await Stream.fromIterable([Zip.file('blender_manifest.toml', new TextEncoder().encode(manifestText))]).pipe(Stream.pipeThroughChannel(Zip.encode()), Stream.mkUint8Array, Effect.runPromise);
    writeFileSync(destination, bytes);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender:install', () => {
    it.for(['Installed', 'Reinstalled'])('installs the matching host-platform archive when blender reports STATUS %s', async (status, { workspace }) => {
        const log = join(workspace.root, 'blender-args.log');
        const enabled = join(workspace.root, 'blender-enabled.log');
        const repository = join(workspace.root, 'custom extensions');
        const payload = join(repository, 'marker_tools', 'payload.txt');
        const sibling = join(repository, 'another_addon', 'payload.txt');
        mkdirSync(dirname(sibling), { recursive: true });
        writeFileSync(sibling, 'other extension');
        mkdirSync(dirname(payload), { recursive: true });
        writeFileSync(payload, 'previous version');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            blender: [
                'case "$1" in',
                '--factory-startup)',
                `    printf '%s\\n' "$@" > "${log}"`,
                '    mkdir "$BLENDER_USER_EXTENSIONS/user_default/marker_tools"',
                '    printf current > "$BLENDER_USER_EXTENSIONS/user_default/marker_tools/payload.txt"',
                `    printf 'STATUS ${status} "marker_tools"\\n' ;;`,
                '--background)',
                '    case "$5" in',
                `    *json.dumps*) printf '%s\\n' 'REPOSITORY ${JsonString(repository)}' ;;`,
                `    *addon_enable*) test "$(cat "${payload}")" = current && printf enabled > "${enabled}" ;;`,
                '    *) exit 1 ;;',
                '    esac ;;',
                '*) exit 1 ;;',
                'esac',
            ].join('\n'),
        });
        workspace.install(PLUGIN_MANIFEST).write({
            '.gitignore': 'node_modules\n.bin\n.artifacts\n',
            'tools/blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\ntype = "add-on"\nplatforms = ["${FOREIGN}", "${HOST}"]\n`,
        });
        const archive = `.artifacts/blender/marker_tools/marker_tools-1.2.3-${HOST.replace('-', '_')}.zip`;
        await packArchive(workspace, `.artifacts/blender/marker_tools/marker_tools-1.2.3-${FOREIGN.replace('-', '_')}.zip`, `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\ntype = "add-on"\nplatforms = ["${FOREIGN}"]\n`);
        await packArchive(workspace, archive, `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\ntype = "add-on"\nplatforms = ["${HOST}"]\n`);
        const graph = await workspace.graph(blender, SETTINGS);

        const result = await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' });

        expect(result).toStrictEqual({ success: true });
        expect(readFileSync(log, 'utf-8').trim().split('\n')).toStrictEqual(['--factory-startup', '--offline-mode', '--command', 'extension', 'install-file', '--repo', 'user_default', join(workspace.root, archive)]);
        expect(readFileSync(payload, 'utf-8')).toBe('current');
        expect(readFileSync(sibling, 'utf-8')).toBe('other extension');
        expect(readFileSync(enabled, 'utf-8')).toBe('enabled');
    });

    it('prefers explicit blenderBin and falls back to BLENDER_BIN environment variable', async ({ workspace }) => {
        const envLog = join(workspace.root, 'env-bin.log');
        const optLog = join(workspace.root, 'opt-bin.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            'env-blender': `printf 'env' > "${envLog}"\nprintf 'STATUS Installed "marker_tools"\\n'`,
            'opt-blender': `printf 'opt' > "${optLog}"\nprintf 'STATUS Installed "marker_tools"\\n'`,
        });
        vi.stubEnv('BLENDER_BIN', 'env-blender');
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n');
        const graph = await workspace.graph(blender, SETTINGS);

        await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' });
        await workspace.execute(install, { graph, project: 'marker_tools', target: 'install' }, { blenderBin: 'opt-blender' });

        expect(readFileSync(envLog, 'utf-8')).toBe('env');
        expect(readFileSync(optLog, 'utf-8')).toBe('opt');
    });

    it('refuses when blender exits 0 without reporting STATUS Installed or Reinstalled', async ({ workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), { blender: 'echo "quiet noop"' });
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n' });
        await packArchive(workspace, '.artifacts/blender/marker_tools/marker_tools-1.2.3.zip', 'schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\n');
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(install, { graph, project: 'marker_tools', target: 'install' })).rejects.toThrow(/marker_tools-1\.2\.3\.zip: refused \(quiet noop\)$/u);
    });

    it('refuses when only foreign-platform or wrong-version archives exist', async ({ workspace }) => {
        Workspace.prependPath(join(workspace.root, '.bin'), { blender: 'exit 0' });
        workspace.install(PLUGIN_MANIFEST).write({ '.gitignore': 'node_modules\n.bin\n.artifacts\n', 'tools/blender_manifest.toml': `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["${FOREIGN}", "${HOST}"]\n` });
        await packArchive(workspace, `.artifacts/blender/marker_tools/marker_tools-1.2.3-${FOREIGN.replace('-', '_')}.zip`, `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.3"\nplatforms = ["${FOREIGN}"]\n`);
        await packArchive(workspace, `.artifacts/blender/marker_tools/marker_tools-1.2.2-${HOST.replace('-', '_')}.zip`, `schema_version = "1.0.0"\nid = "marker_tools"\nversion = "1.2.2"\nplatforms = ["${HOST}"]\n`);
        const graph = await workspace.graph(blender, SETTINGS);

        await expect(workspace.execute(install, { graph, project: 'marker_tools', target: 'install' })).rejects.toThrow('marker_tools:install: missing (built platform archive)');
    });
});
