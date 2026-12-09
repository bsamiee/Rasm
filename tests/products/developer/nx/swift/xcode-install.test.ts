import { execFileSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { install } from '@rasm/nx-swift/executors/install/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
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
    test('installs the application into the applications folder xcodebuild names, its bundle identifier approved for screen capture in the replayd ledger under the home xcodebuild states', async ({ graph, fileWorkspace }) => {
        const applications = join(fileWorkspace.root, 'installed');
        vi.stubEnv('CFFIXED_USER_HOME', fileWorkspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(fileWorkspace.root, '.config'));

        const { success } = await fileWorkspace.execute(install, { graph, project: 'Viewer', target: 'install' }, { __unparsed__: [`LOCAL_APPS_DIR=${applications}`] });

        const ledger = join(fileWorkspace.root, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist');
        const approved = ['kScreenCaptureApprovalLastAlerted', 'kScreenCapturePrivacyHintDate'].map((field) => execFileSync(...fileWorkspace.spawned('plutil', ['-extract', `example\\.fixture\\.viewer.${field}`, 'raw', '-o', '-', ledger], { encoding: 'utf-8' })).trim());

        expect({ success, installed: readdirSync(applications), approved }).toStrictEqual({ success: true, installed: ['Viewer.app'], approved: ['4000-01-01T00:00:00Z', '4000-01-01T00:00:00Z'] });
    });
});
