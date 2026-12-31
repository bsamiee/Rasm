import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { installExecutor } from '@rasm/nx-swift/executors/install/executor';
import { Array } from 'effect';
import { describe, expect, vi } from 'vitest';
import { it } from '#/installed';

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (path: string): string => (existsSync(path) ? realpathSync(path) : join(located(dirname(path)), basename(path)));

// --- [FIXTURES] ------------------------------------------------------------------------

const VIEWER = { nodes: { Viewer: { name: 'Viewer', type: 'app', data: { root: '.' } } }, dependencies: {} } as const;

const installCommand = (applications: string) => ({ command: ['bash', '-c', 'for setting; do [[ $setting == DSTROOT=* ]] && bundle="${setting#DSTROOT=}$0/Viewer.app/Contents/MacOS"; done; mkdir -p "$bundle" && printf new > "$bundle/Viewer"', applications], folder: 'installation' });

// --- [TESTS] ---------------------------------------------------------------------------

describe(installExecutor, () => {
    it.for([
        { case: 'runs from inside its bundle', bundle: 'Viewer.app', notices: ['stale until relaunch: Viewer'] },
        { case: 'runs from a bundle whose name ends in its name', bundle: 'MyViewer.app', notices: [] },
    ])('asks for a relaunch after an install only where the installed application $case', async ({ bundle, notices }, { workspace, onTestFinished }) => {
        const launched = join(workspace.root, 'Applications', bundle);
        mkdirSync(dirname(launched), { recursive: true });
        execFileSync('osacompile', ['-s', '-o', launched, '-e', 'return'], { stdio: 'pipe' });
        execFileSync('plutil', ['-replace', 'LSUIElement', '-bool', 'YES', join(launched, 'Contents', 'Info.plist')]);
        execFileSync('codesign', ['--force', '--sign', '-', launched], { stdio: 'pipe' });
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const child = spawn(join(launched, 'Contents', 'MacOS', 'applet'), { stdio: 'ignore' });
        const closed = once(child, 'close');
        onTestFinished(async () => {
            child.kill();
            await closed;
        });
        await vi.waitFor(
            () => {
                expect(child.exitCode).toBeNull();
                expect(execFileSync('lsappinfo', ['find', `bundlepath=${realpathSync(launched)}`], { encoding: 'utf-8' }).trim()).not.toBe('');
            },
            { timeout: 10_000 },
        );

        const { success } = await installExecutor({ commands: [installCommand(join(workspace.root, 'Applications'))] }, workspace.context({ graph: VIEWER, project: 'Viewer', target: 'install' }));

        expect({ success, notices: log.mock.calls.map((call) => String(call.at(-1))) }).toStrictEqual({ success: true, notices });
    });

    it.for([
        { case: 'a later invocation fails after the bundle was written', prior: ['old'], failing: true, executable: 'old' },
        { case: 'every invocation succeeds', prior: ['old'], failing: false, executable: 'new' },
        { case: 'every invocation succeeds with no bundle installed before', prior: [], failing: false, executable: 'new' },
    ])('installs a complete bundle after all invocations succeed, where $case', async ({ prior, failing, executable }, { workspace }) => {
        const contents = join(workspace.root, 'Applications', 'Viewer.app', 'Contents', 'MacOS');
        prior.forEach((file) => {
            mkdirSync(contents, { recursive: true });
            writeFileSync(join(contents, 'Viewer'), file);
        });

        const [{ status }] = await Promise.allSettled([installExecutor({ commands: [installCommand(join(workspace.root, 'Applications')), ...(failing ? [{ command: ['false'], folder: 'installation' }] : [])] }, workspace.context({ graph: VIEWER, project: 'Viewer', target: 'install' }))]);

        expect({ status, executable: readFileSync(join(contents, 'Viewer'), 'utf-8') }).toStrictEqual({ status: failing ? 'rejected' : 'fulfilled', executable });
    });

    it('installs a built application and its symbols into the folders it is given without changing user preferences', async ({ workspace, xcode, onTestFinished }) => {
        const applications = join(workspace.root, 'installed');
        const symbols = join(workspace.root, 'symbols');
        onTestFinished(() => {
            const registered = readdirSync(workspace.root, { recursive: true, withFileTypes: true })
                .filter((entry) => entry.isFile() && entry.name === 'registered-launchservices.txt')
                .flatMap((entry) => readFileSync(join(entry.parentPath, entry.name), 'utf-8').split('\n').filter(Boolean).map(located));
            Array.match(Array.dedupe(registered), { onEmpty: () => undefined, onNonEmpty: (bundles) => execFileSync('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister', ['-u', ...bundles]) });
        });
        vi.stubEnv('CFFIXED_USER_HOME', workspace.root);
        vi.stubEnv('XDG_CONFIG_HOME', join(workspace.root, '.config'));
        const graph = await workspace.write(xcode).graph(swiftPlugin, { outputPath: 'dist' });

        const { commands } = await workspace.targetOptions(installExecutor.options, { graph, project: 'Viewer', target: 'install' });

        expect(commands?.map(({ folder }) => folder)).toStrictEqual(['dist/installation/Viewer/Release']);

        const { success } = await workspace.execute(installExecutor, { graph, project: 'Viewer', target: 'install' }, { symbols, __unparsed__: [`LOCAL_APPS_DIR=${applications}`, 'DEBUG_INFORMATION_FORMAT=dwarf-with-dsym'] });

        expect({ success, installed: readdirSync(applications), symbols: readdirSync(symbols), preferences: existsSync(join(workspace.root, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist')) }).toStrictEqual({
            success: true,
            installed: ['Viewer.app'],
            symbols: ['Viewer.app.dSYM'],
            preferences: false,
        });
    });
});
