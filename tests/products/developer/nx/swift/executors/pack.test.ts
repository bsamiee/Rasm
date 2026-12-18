import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pack } from '@rasm/nx-swift/executors/pack/executor';
import { expect, vi } from 'vitest';
import { test } from '#/xcode-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIEWER = { nodes: { Viewer: { name: 'Viewer', type: 'app', data: { root: '.' } } }, dependencies: {} } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test
    .extend('unnotarized', { auto: true }, ({}) => {
        ['ASC_API_KEY_P8', 'ASC_API_KEY_ID', 'ASC_API_ISSUER_ID'].forEach((key) => {
            vi.stubEnv(key, undefined);
        });
    })
    .extend('archived', ({ workspace, plist }) =>
        workspace.write({
            'Viewer.xcarchive/Info.plist': plist({ ApplicationProperties: { ApplicationPath: 'Applications/Viewer.app' } }),
            'Viewer.xcarchive/Products/Applications/Viewer.app/Contents/Info.plist': plist({ CFBundleName: 'Viewer' }),
            'Viewer.xcarchive/Products/Applications/Viewer.app/Contents/MacOS/Viewer': '#!/bin/sh\n',
        }),
    );

it('zips the application an archive states with the bundle at the root of the zip', async ({ archived }) => {
    const { success } = await pack({ exports: [{ archive: 'Viewer.xcarchive', outputDir: 'out', run: ['true'] }] }, archived.context({ graph: VIEWER, project: 'Viewer', target: 'pack' }));
    execFileSync(...archived.spawned('ditto', ['-x', '-k', join(archived.root, 'out', 'Viewer.zip'), join(archived.root, 'unpacked')]));

    expect({ success, files: readdirSync(join(archived.root, 'unpacked'), { recursive: true, encoding: 'utf-8' }).toSorted() }).toStrictEqual({ success: true, files: ['Viewer.app', 'Viewer.app/Contents', 'Viewer.app/Contents/Info.plist', 'Viewer.app/Contents/MacOS', 'Viewer.app/Contents/MacOS/Viewer'] });
});

it('exports a release through the ExportOptions plist it names into a disk image, skipping notarization where ASC_API credentials are absent', async ({ archived, plist }) => {
    const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
    archived.write({ '.config/xcode/ExportOptions.plist': plist({ method: 'developer-id' }) }).commands({
        xcodebuild: String.raw`
while [ "$#" -gt 0 ]; do
    case "$1" in
        -exportPath) export_path="$2"; shift 2 ;;
        -exportOptionsPlist) printf '%s\n' "$2" > "${archived.root}/export-options.txt"; shift 2 ;;
        *) shift ;;
    esac
done
/bin/mkdir -p "${'$'}{export_path}/Viewer.app/Contents"
printf 'app\n' > "${'$'}{export_path}/Viewer.app/Contents/Info.plist"
`,
        diskutil: String.raw`
for last; do :; done
printf 'dmg\n' > "$last"
`,
    });

    const { success } = await pack({ release: true, exportOptions: '.config/xcode/ExportOptions.plist', exports: [{ archive: 'Viewer.xcarchive', outputDir: 'out' }] }, archived.context({ graph: VIEWER, project: 'Viewer', target: 'pack', configuration: 'release' }));

    expect({ success, image: existsSync(join(archived.root, 'out', 'Viewer.dmg')), exportOptions: readFileSync(join(archived.root, 'export-options.txt'), 'utf-8').trim(), logged: log.mock.calls.map((call) => String(call.at(-1))) }).toStrictEqual({
        success: true,
        image: true,
        exportOptions: join(archived.root, '.config/xcode/ExportOptions.plist'),
        logged: [expect.stringMatching(/^skipped notarization of .*Viewer\.dmg: ASC_API_KEY_P8, ASC_API_KEY_ID, ASC_API_ISSUER_ID not set$/v)],
    });
});

it('writes no file on a dry run', async ({ workspace }) => {
    vi.spyOn(console, 'log').mockReturnValue(undefined);

    const { success } = await pack({ release: true, dryRun: true, exports: [{ archive: 'Viewer.xcarchive', outputDir: 'out' }] }, workspace.context({ graph: VIEWER, project: 'Viewer', target: 'pack', configuration: 'release' }));

    expect({ success, written: existsSync(join(workspace.root, 'out')) }).toStrictEqual({ success: true, written: false });
});
