import { execFileSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { execute as installExecutor } from '@rasm/nx-swift/executors/install';
import { it as nx } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { modular, unregisterLaunchServices } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = nx.extend('ready', { scope: 'file' }, async ({ fileWorkspace }, { onCleanup }) => {
    onCleanup(() => {
        unregisterLaunchServices(fileWorkspace.root);
    });
    const graph = await modular(fileWorkspace, {}).graph(swiftPlugin, { outputPath: 'dist' });
    return { root: fileWorkspace.root, graph, workspace: fileWorkspace };
});

describe('live Xcode application archive and install', () => {
    it('installs the application into the applications folder xcodebuild names, its bundle identifier approved for screen capture in the replayd ledger under the home xcodebuild states', async ({ ready: { root, graph, workspace }, onTestFinished }) => {
        const applications = join(root, 'installed');
        vi.stubEnv('CFFIXED_USER_HOME', root);
        vi.stubEnv('XDG_CONFIG_HOME', join(root, '.config'));
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const { success } = await workspace.execute(installExecutor, graph, 'Viewer', 'install', undefined, { __unparsed__: [`LOCAL_APPS_DIR=${applications}`] });

        const ledger = join(root, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist');
        const approved = ['kScreenCaptureApprovalLastAlerted', 'kScreenCapturePrivacyHintDate'].map((field) => execFileSync(...workspace.spawned('plutil', ['-extract', `example\\.fixture\\.viewer.${field}`, 'raw', '-o', '-', ledger], { encoding: 'utf-8' })).trim());

        expect({ success, installed: readdirSync(applications), approved }).toStrictEqual({ success: true, installed: ['Viewer.app'], approved: ['4000-01-01T00:00:00Z', '4000-01-01T00:00:00Z'] });
    });
});
