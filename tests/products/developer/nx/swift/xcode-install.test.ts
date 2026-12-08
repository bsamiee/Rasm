import { execFileSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { installSwift } from '@rasm/nx-swift/executors/install';
import * as Testing from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { modular, unregisterLaunchServices } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = Testing.it.extend('graph', { scope: 'file' }, ({ fileWorkspace }, { onCleanup }) => {
    onCleanup(() => {
        unregisterLaunchServices(fileWorkspace.root);
    });
    return modular(fileWorkspace, {}).graph(swiftPlugin, { outputPath: 'dist' });
});

describe('live Xcode application archive and install', () => {
    it('installs the application into the applications folder xcodebuild names, its bundle identifier approved for screen capture in the replayd ledger under the home xcodebuild states', async ({ graph, fileWorkspace: workspace }) => {
        const applications = join(workspace.root, 'installed');
        vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(workspace.root, '.config'));

        const { success } = await workspace.execute(installSwift, { graph, project: 'Viewer', target: 'install' }, { __unparsed__: [`LOCAL_APPS_DIR=${applications}`] });

        const ledger = join(workspace.root, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist');
        const approved = ['kScreenCaptureApprovalLastAlerted', 'kScreenCapturePrivacyHintDate'].map((field) => execFileSync(...workspace.spawned('plutil', ['-extract', `example\\.fixture\\.viewer.${field}`, 'raw', '-o', '-', ledger], { encoding: 'utf-8' })).trim());

        expect({ success, installed: readdirSync(applications), approved }).toStrictEqual({ success: true, installed: ['Viewer.app'], approved: ['4000-01-01T00:00:00Z', '4000-01-01T00:00:00Z'] });
    });
});
