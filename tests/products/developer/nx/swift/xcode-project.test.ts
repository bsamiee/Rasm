import { XcodeProject } from '@rasm/nx-swift/xcode-project';
import { NxRuntime } from '@rasm/nx/runtime';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const CONFIGS = { kind: 'group', name: 'Configs', path: 'Configs', children: [{ path: 'Base.xcconfig' }] };

// --- [TESTS] ---------------------------------------------------------------------------

describe(XcodeProject.read, () => {
    test('reads configurations, xcconfig includes, conditional settings, expanded macros, test plans, and the SUFeedURL of an archive', async ({ workspace, application, plist }) => {
        workspace.write({
            ...application('Viewer.xcodeproj', {
                project: {
                    configurations: ['Debug', 'Release'].map((name) => ({ name, file: 'Configs/Base.xcconfig' })),
                    packages: [
                        { kind: 'local', path: 'Core' },
                        { kind: 'local', path: 'Unlinked' },
                    ],
                    files: [CONFIGS],
                },
                target: { 'build-settings': { INFOPLIST_FILE: '$(SRCROOT)/Info.plist' }, 'package-product-members': [{ package: 'Core', 'product-name': 'CoreKit', 'build-phase': { 'build-phase': 'frameworks' } }] },
                actions: '<TestAction buildConfiguration="Debug"><TestPlans><TestPlanReference reference="container:Viewer.xctestplan" default="YES"/><TestPlanReference reference="container:Performance.xctestplan"/></TestPlans></TestAction>',
            }),
            'Configs/Base.xcconfig': '#include "Shared.xcconfig"\n#include? "OptionalMissing.xcconfig"\nCODE_SIGN_ENTITLEMENTS = Debug.entitlements\nCODE_SIGN_ENTITLEMENTS[config=Release] = $(SIGNING_FOLDER)/Release.entitlements\n',
            'Configs/Shared.xcconfig': 'SIGNING_FOLDER = Signing\nSPARKLE_FEED_URL = https:/$()/updates.example.com/$(PRODUCT_NAME)/appcast.xml\n',
            'Info.plist': plist({ SUFeedURL: '$(SPARKLE_FEED_URL)' }),
            'Debug.entitlements': '',
            'Signing/Release.entitlements': '',
            'Viewer.xctestplan': '{"testTargets":[{"target":{"containerPath":"container:Viewer.xcodeproj","identifier":"ViewerTests"}}]}',
            'Performance.xctestplan':
                '{"defaultOptions":{"codeCoverage":true},"testTargets":[{"enabled":false,"target":{"containerPath":"container:Viewer.xcodeproj","identifier":"DisabledTests"}},{"selectedTests":["Rendering/timing()"],"target":{"containerPath":"container:Viewer.xcodeproj","identifier":"ViewerTests","name":"Viewer Speed"}}]}',
            'Apps.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?><Workspace version="1.0"><FileRef location="group:Viewer.xcodeproj"/></Workspace>',
        });

        const {
            failures,
            containers: [viewer, apps],
        } = await NxRuntime(XcodeProject.read(workspace.root, ['Viewer.xcodeproj/project.xcproj', 'Apps.xcworkspace/contents.xcworkspacedata']));

        expect({ failures, inputs: viewer?.inputs, referencedContainers: viewer?.referencedContainers, packageProducts: viewer?.packageProducts, buildFiles: viewer?.buildFiles, archive: viewer?.schemes[0]?.archive, plans: viewer?.schemes[0]?.plans, members: apps?.referencedContainers }).toStrictEqual({
            failures: [],
            inputs: ['Configs/Base.xcconfig', 'Configs/Shared.xcconfig', 'Debug.entitlements', 'Info.plist', 'Performance.xctestplan', 'Signing/Release.entitlements', 'Viewer.xctestplan'],
            referencedContainers: ['Core', 'Unlinked'],
            packageProducts: { Core: ['CoreKit'], Unlinked: [] },
            buildFiles: ['Sources'],
            archive: { configuration: 'Release', feed: 'https://updates.example.com/Viewer/appcast.xml' },
            plans: [
                { file: 'Viewer.xctestplan', name: 'Viewer', default: true, entries: [{ container: 'Viewer.xcodeproj', target: 'ViewerTests' }] },
                { file: 'Performance.xctestplan', name: 'Performance', default: false, entries: [{ container: 'Viewer.xcodeproj', target: 'ViewerTests', partial: true }], codeCoverage: true },
            ],
            members: ['Viewer.xcodeproj'],
        });
    });

    test.for([
        {
            case: 'a configuration file that is missing',
            container: 'Missing.xcodeproj',
            project: { configurations: [{ name: 'Debug', file: 'Configs/Base.xcconfig' }, 'Release'], files: [CONFIGS] },
            settings: {},
            files: {},
            failure: /^Missing\.xcodeproj missing project baseConfigurationReference: Configs\/Base\.xcconfig$/v,
        },
        { case: 'a macro expanding to nothing', container: 'Unresolved.xcodeproj', project: {}, settings: { INFOPLIST_FILE: '$(PLATFORM_DIR)/Info.plist' }, files: {}, failure: /^Unresolved\.xcodeproj missing target Unresolved INFOPLIST_FILE resolves to nothing$/v },
        { case: 'an Info.plist that is no plist', container: 'Plist.xcodeproj', project: {}, settings: { INFOPLIST_FILE: '$(SRCROOT)/Info.plist' }, files: { 'Info.plist': 'not xml at all' }, failure: /^Info\.plist undecodable /v },
        { case: 'a project.xcproj that is no JSON', container: 'Broken.xcodeproj', project: {}, settings: {}, files: { 'Broken.xcodeproj/project.xcproj': 'not json at all' }, failure: /^Broken\.xcodeproj undecodable /v },
    ])('fails a container holding $case, naming the file at fault', async ({ container, project, settings, files, failure }, { workspace, application }) => {
        workspace.write({ ...application(container, { project, target: { 'build-settings': settings } }), ...files });

        const { failures, containers } = await NxRuntime(XcodeProject.read(workspace.root, [`${container}/project.xcproj`]));

        expect(containers).toStrictEqual([]);
        expect(failures.map(({ error }) => error.message)).toStrictEqual([expect.stringMatching(failure)]);
    });

    test('reads the value a setting states for the SDK of its target, and looks for no file below a base a setting of Xcode places', async ({ workspace, application }) => {
        workspace.write({
            ...application('Viewer.xcodeproj', {
                project: {
                    files: [
                        { path: '<USER:SHARED_SOURCES>/Shared', 'target-membership': ['Viewer'], children: [{ path: 'Shared.swift', 'target-membership': ['Viewer'] }] },
                        { path: 'App.swift', 'target-membership': ['Viewer'] },
                    ],
                },
                target: { 'build-settings': { CODE_SIGN_ENTITLEMENTS: 'Missing.entitlements', 'CODE_SIGN_ENTITLEMENTS[sdk=macosx*]': 'Mac.entitlements', 'CODE_SIGN_ENTITLEMENTS[sdk=iphoneos*]': 'Phone.entitlements' } },
            }),
            'Mac.entitlements': '',
        });

        const { containers, failures } = await NxRuntime(XcodeProject.read(workspace.root, ['Viewer.xcodeproj/project.xcproj']));

        expect({ failures, inputs: containers[0]?.inputs, buildFiles: containers[0]?.buildFiles }).toStrictEqual({ failures: [], inputs: ['Mac.entitlements'], buildFiles: ['App.swift', 'Sources'] });
    });

    test.for([
        { case: 'an archive configuration skipping install', actions: '', archive: undefined },
        { case: 'an ArchiveAction choosing a configuration that installs', actions: '<ArchiveAction buildConfiguration="Debug" revealArchiveInOrganizer="YES"/>', archive: { configuration: 'Debug' } },
    ])('archives a scheme by $case', async ({ actions, archive }, { workspace, application }) => {
        workspace.write(application('Viewer.xcodeproj', { target: { 'build-settings': { 'SKIP_INSTALL[config=Release]': 'YES' } }, actions }));

        const { containers } = await NxRuntime(XcodeProject.read(workspace.root, ['Viewer.xcodeproj/project.xcproj']));

        expect(containers[0]?.schemes[0]?.archive).toStrictEqual(archive);
    });
});
