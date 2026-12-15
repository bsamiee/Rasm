import { existsSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { install } from '@rasm/nx-swift/executors/install/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend('graph', { scope: 'file' }, ({ fileWorkspace }, { onCleanup }) => {
    onCleanup(() => {
        Fixture.unregisterLaunchServices(fileWorkspace.root);
    });
    return Fixture.modular(fileWorkspace, {}).graph(swiftPlugin, { outputPath: 'dist' });
});

describe('live Xcode application archive and install', () => {
    test('installs the archived application and its symbols into the requested folders without changing user preferences', async ({ graph, fileWorkspace }) => {
        const applications = join(fileWorkspace.root, 'installed');
        const symbols = join(fileWorkspace.root, 'symbols');
        vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));

        const { success } = await fileWorkspace.execute(install, { graph, project: 'Viewer', target: 'install' }, { symbols, __unparsed__: [`LOCAL_APPS_DIR=${applications}`, 'DEBUG_INFORMATION_FORMAT=dwarf-with-dsym'] });

        const ledger = join(fileWorkspace.root, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist');

        expect({ success, installed: readdirSync(applications), symbols: readdirSync(symbols), changedPreferences: existsSync(ledger) }).toStrictEqual({ success: true, installed: ['Viewer.app'], symbols: ['Viewer.app.dSYM'], changedPreferences: false });
    });
});
