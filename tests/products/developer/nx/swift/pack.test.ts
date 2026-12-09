import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { packSwift } from '@rasm/nx-swift/executors/pack';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE = {
    'Viewer.xcarchive/Info.plist': '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>ApplicationProperties</key><dict><key>ApplicationPath</key><string>Applications/Viewer.app</string></dict></dict></plist>\n',
    'Viewer.xcarchive/Products/Applications/Viewer.app/Contents/Info.plist': '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleName</key><string>Viewer</string></dict></plist>\n',
    'Viewer.xcarchive/Products/Applications/Viewer.app/Contents/MacOS/Viewer': '#!/bin/sh\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pack', () => {
    it('zips the application an archive states with the bundle at the root of the zip by default', async ({ workspace }) => {
        ['ASC_API_KEY_P8', 'ASC_API_KEY_ID', 'ASC_API_ISSUER_ID'].forEach((key) => {
            vi.stubEnv(key, undefined);
        });
        workspace.write(ARCHIVE);

        const { success } = await packSwift({ exports: [{ archive: 'Viewer.xcarchive', outputDir: 'out', run: ['true'] }] }, workspace.context({ graph: { nodes: { Viewer: { name: 'Viewer', type: 'app', data: { root: '.' } } }, dependencies: {} }, project: 'Viewer', target: 'pack' }));
        const unpacked = join(workspace.root, 'unpacked');
        execFileSync(...workspace.spawned('ditto', ['-x', '-k', join(workspace.root, 'out', 'Viewer.zip'), unpacked]));

        expect({
            success,
            files: readdirSync(unpacked, { recursive: true, encoding: 'utf-8' }).toSorted(),
        }).toStrictEqual({
            success: true,
            files: ['Viewer.app', 'Viewer.app/Contents', 'Viewer.app/Contents/Info.plist', 'Viewer.app/Contents/MacOS', 'Viewer.app/Contents/MacOS/Viewer'],
        });
    });

    it('exports with ExportOptions.plist and creates a disk image under release, skipping notarization cleanly when ASC_API credentials are absent', async ({ workspace, onTestFinished }) => {
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        ['ASC_API_KEY_P8', 'ASC_API_KEY_ID', 'ASC_API_ISSUER_ID'].forEach((key) => {
            vi.stubEnv(key, undefined);
        });
        onTestFinished(() => {
            log.mockRestore();
        });
        workspace.write({
            ...ARCHIVE,
            '.config/xcode/ExportOptions.plist': '<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>\n',
        });
        Workspace.prependPath(join(workspace.root, '.bin'), {
            xcodebuild: String.raw`
export_path=""
plist_path=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -exportPath) export_path="$2"; shift 2 ;;
        -exportOptionsPlist) plist_path="$2"; shift 2 ;;
        *) shift ;;
    esac
done
printf '%s\n' "$plist_path" > "${workspace.root}/used-export-options.txt"
/bin/mkdir -p "${'$'}{export_path}/Viewer.app/Contents"
printf 'app\n' > "${'$'}{export_path}/Viewer.app/Contents/Info.plist"
`,
            diskutil: String.raw`
last=""
for arg in "$@"; do last="$arg"; done
printf 'dmg\n' > "$last"
`,
        });

        const { success } = await packSwift({ release: true, exports: [{ archive: 'Viewer.xcarchive', outputDir: 'out' }] }, workspace.context({ graph: { nodes: { Viewer: { name: 'Viewer', type: 'app', data: { root: '.' } } }, dependencies: {} }, project: 'Viewer', target: 'pack', configuration: 'release' }));

        expect({
            success,
            dmgExists: existsSync(join(workspace.root, 'out', 'Viewer.dmg')),
            usedPlist: readFileSync(join(workspace.root, 'used-export-options.txt'), 'utf-8').trim(),
            logged: log.mock.calls.map((call) => String(call.at(-1))),
        }).toStrictEqual({
            success: true,
            dmgExists: true,
            usedPlist: join(workspace.root, '.config', 'xcode', 'ExportOptions.plist'),
            logged: [expect.stringMatching(/^skipped notarization of .*Viewer\.dmg: ASC_API_KEY_P8, ASC_API_KEY_ID, ASC_API_ISSUER_ID not set$/u)],
        });
    });

    it('previews packaging in dryRun mode without writing any file', async ({ workspace, onTestFinished }) => {
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        ['ASC_API_KEY_P8', 'ASC_API_KEY_ID', 'ASC_API_ISSUER_ID'].forEach((key) => {
            vi.stubEnv(key, undefined);
        });
        onTestFinished(() => {
            log.mockRestore();
        });

        const { success } = await packSwift(
            { release: true, dryRun: true, exports: [{ archive: 'Viewer.xcarchive', outputDir: 'out' }] },
            workspace.context({ graph: { nodes: { Viewer: { name: 'Viewer', type: 'app', data: { root: '.' } } }, dependencies: {} }, project: 'Viewer', target: 'pack', configuration: 'release' }),
        );

        expect({
            success,
            outExists: existsSync(join(workspace.root, 'out')),
            logged: log.mock.calls.map((call) => String(call.at(-1))),
        }).toStrictEqual({
            success: true,
            outExists: false,
            logged: ['would package app (dmg) into out from Viewer.xcarchive', 'dry-run notarization: ASC_API_KEY_P8, ASC_API_KEY_ID, ASC_API_ISSUER_ID not set'],
        });
    });
});
