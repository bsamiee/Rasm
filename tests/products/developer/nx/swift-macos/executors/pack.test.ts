import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { packExecutor } from '@rasm/nx-swift/executors/pack/executor';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const VIEWER = { nodes: { Viewer: { name: 'Viewer', type: 'app', data: { root: '.' } } }, dependencies: {} } as const;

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

// --- [TESTS] ---------------------------------------------------------------------------

it('zips the application an archive states with the bundle at the root of the zip', async ({ archived }) => {
    const { success } = await packExecutor({ archives: [{ path: 'Viewer.xcarchive', outputPath: 'out' }] }, archived.context({ graph: VIEWER, project: 'Viewer', target: 'pack' }));
    execFileSync(...archived.spawned('ditto', ['-x', '-k', join(archived.root, 'out', 'Viewer.zip'), join(archived.root, 'unpacked')]));

    expect({ success, files: readdirSync(join(archived.root, 'unpacked'), { recursive: true, encoding: 'utf-8' }).toSorted() }).toStrictEqual({ success: true, files: ['Viewer.app', 'Viewer.app/Contents', 'Viewer.app/Contents/Info.plist', 'Viewer.app/Contents/MacOS', 'Viewer.app/Contents/MacOS/Viewer'] });
});

it('exports a release through the ExportOptions plist it names into a disk image, and notarizes it before delivery', async ({ archived, plist }) => {
    ['ASC_API_KEY_P8', 'ASC_API_KEY_ID', 'ASC_API_ISSUER_ID'].forEach((key) => {
        vi.stubEnv(key, 'fixture');
    });
    archived.write({ '.config/xcode/ExportOptions.plist': plist({ method: 'developer-id' }) }).commands({
        codesign: 'exit 0',
        syspolicy_check: 'exit 0',
        xcrun: `echo "$1" >> "${archived.root}/notary.txt"`,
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

    const { success } = await packExecutor({ release: true, exportOptions: '.config/xcode/ExportOptions.plist', archives: [{ path: 'Viewer.xcarchive', outputPath: 'out' }] }, archived.context({ graph: VIEWER, project: 'Viewer', target: 'pack', configuration: 'release' }));

    expect({ success, image: existsSync(join(archived.root, 'out', 'Viewer.dmg')), exportOptions: readFileSync(join(archived.root, 'export-options.txt'), 'utf-8').trim(), logged: readFileSync(join(archived.root, 'notary.txt'), 'utf-8').trim().split('\n') }).toStrictEqual({
        success: true,
        image: true,
        exportOptions: join(archived.root, '.config/xcode/ExportOptions.plist'),
        logged: ['notarytool', 'stapler'],
    });
});
