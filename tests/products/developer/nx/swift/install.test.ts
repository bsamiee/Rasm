import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { constants, copyFileSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { install } from '@rasm/nx-swift/executors/install/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIEWER = { nodes: { Viewer: { name: 'Viewer', type: 'app', data: { root: '.' } } }, dependencies: {} } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const archiving = (INSTALL_PATH: string) => [
    'sh',
    '-c',
    'if [ "$2" = -showBuildSettings ]; then printf %s "$0"; else bundle="$3/Products$1/Viewer.app/Contents/MacOS"; mkdir -p "$bundle" && printf new > "$bundle/Viewer"; fi',
    Formatter.formatJson([{ action: 'archive', buildSettings: { PRODUCT_TYPE: 'com.apple.product-type.application', TARGET_BUILD_DIR: 'build', FULL_PRODUCT_NAME: 'Viewer.app', INSTALL_PATH, HOME: INSTALL_PATH } }]),
    INSTALL_PATH,
];

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('install executor', () => {
    it.for([
        { case: 'runs from inside its bundle', bundle: 'Viewer.app', notices: ['stale until relaunch: Viewer'] },
        { case: 'runs from a bundle whose name ends in its name', bundle: 'MyViewer.app', notices: [] },
    ])('asks for a relaunch after an install only where the installed application $case', async ({ bundle, notices }, { workspace, onTestFinished }) => {
        const installed = join(workspace.root, 'Applications');
        const launched = join(workspace.root, 'Applications', bundle, 'Contents', 'MacOS', 'Viewer');
        mkdirSync(join(launched, '..'), { recursive: true });
        copyFileSync(execPath, launched, constants.COPYFILE_FICLONE);
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const child = spawn(launched, ['-e', 'setTimeout(() => {}, 60_000)'], { stdio: 'ignore' });
        onTestFinished(() => {
            child.kill();
        });
        await once(child, 'spawn');

        const { success } = await install({ runs: [archiving(installed)] }, workspace.context({ graph: VIEWER, project: 'Viewer', target: 'install' }));

        expect({ success, notices: log.mock.calls.map((call) => String(call.at(-1))) }).toStrictEqual({ success: true, notices });
    });

    it.for([
        { case: 'later invocation fails after bundle was written', installed: true, failing: true, executable: 'old' },
        { case: 'every invocation succeeds', installed: true, failing: false, executable: 'new' },
        { case: 'every invocation succeeds with no bundle installed before', installed: false, failing: false, executable: 'new' },
    ])('installs the bundle its invocations archive only as a whole, where $case', async ({ installed, failing, executable }, { workspace }) => {
        const contents = join(workspace.root, 'Applications', 'Viewer.app', 'Contents', 'MacOS');
        if (installed) {
            mkdirSync(contents, { recursive: true });
            writeFileSync(join(contents, 'Viewer'), 'old');
        }

        const [{ status }] = await Promise.allSettled([install({ runs: [archiving(join(workspace.root, 'Applications')), ...(failing ? [['false']] : [])] }, workspace.context({ graph: VIEWER, project: 'Viewer', target: 'install' }))]);

        expect({ status, executable: readFileSync(join(contents, 'Viewer'), 'utf-8') }).toStrictEqual({ status: failing ? 'rejected' : 'fulfilled', executable });
    });
});
