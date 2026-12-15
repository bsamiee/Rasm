import { XcodeProject } from '@rasm/nx-swift/xcode-project';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFERENCE = '<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000002" BuildableName="Viewer.app" BlueprintName="Viewer" ReferencedContainer="container:Viewer.xcodeproj"/>';
const CONFIG_GROUP = '{ "kind": "group", "name": "Configs", "path": "Configs", "children": [ { "path": "Base.xcconfig" } ] },';

// --- [OPERATIONS] ----------------------------------------------------------------------

const projectText = ({ configurations = '"Debug", "Release"', packages = '[]', files = '', settings = '', members = '[]' }: { readonly configurations?: string; readonly packages?: string; readonly files?: string; readonly settings?: string; readonly members?: string } = {}) => `{
  "default-configuration": "Release",
  "configurations": [ ${configurations} ],
  "localizations": { "development": "en", "supported": [ "Base" ] },
  "packages": ${packages},
  "files": [
    { "kind": "folder", "path": "Sources", "target-membership": [ "Viewer" ] },
    ${files}
    { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/Viewer.app", "id": "A10000000000000000000001", "type": "wrapper.application", "index": false } ] },
  ],
  "targets": [
    {
      "name": "Viewer",
      "id": "A10000000000000000000002",
      "product": "Products/Viewer.app",
      "product-type": "application",
      "build-phases": [ "compile-sources", "frameworks", "resources" ],
      "build-settings": { "PRODUCT_BUNDLE_IDENTIFIER": "example.fixture.viewer", ${settings} },
      "package-product-members": ${members},
    },
  ],
  "build-settings": { "MARKETING_VERSION": "0.1.0", "PRODUCT_NAME": "$(TARGET_NAME)", "SDKROOT": "macosx" },
}
`;

const schemeText = (extra = '') => `<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2720" version="1.7">
    <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
        <BuildActionEntries>
            <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">${REFERENCE}</BuildActionEntry>
        </BuildActionEntries>
    </BuildAction>
    ${extra}
    <LaunchAction buildConfiguration="Debug"><BuildableProductRunnable runnableDebuggingMode="0">${REFERENCE}</BuildableProductRunnable></LaunchAction>
</Scheme>
`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pure TypeScript XcodeProject analyzer', () => {
    it('parses configurations, xcconfig includes, conditional settings, macro expansion, test plans, and SUFeedURL', async ({ workspace }) => {
        const configurations = '{ "name": "Debug", "file": "Configs/Base.xcconfig" }, { "name": "Release", "file": "Configs/Base.xcconfig" }';
        workspace.write({
            'Viewer.xcodeproj/project.xcproj': projectText({
                configurations,
                files: CONFIG_GROUP,
                packages: '[ { "kind": "local", "path": "Core" }, { "kind": "local", "path": "Unlinked" } ]',
                settings: '"INFOPLIST_FILE": "$(SRCROOT)/Info.plist"',
                members: '[ { "package": "Core", "product-name": "CoreKit", "build-phase": { "build-phase": "frameworks" } } ]',
            }),
            'Viewer.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme': schemeText('<TestAction buildConfiguration="Debug"><TestPlans><TestPlanReference reference="container:Viewer.xctestplan" default="YES"/><TestPlanReference reference="container:Performance.xctestplan"/></TestPlans></TestAction>'),
            'Configs/Base.xcconfig': '#include "Shared.xcconfig"\n#include? "OptionalMissing.xcconfig"\nCODE_SIGN_ENTITLEMENTS = Debug.entitlements\nCODE_SIGN_ENTITLEMENTS[config=Release] = $(SIGNING_FOLDER)/Release.entitlements\n',
            'Configs/Shared.xcconfig': 'SIGNING_FOLDER = Signing\nSPARKLE_FEED_URL = https:/$()/updates.example.com/$(PRODUCT_NAME)/appcast.xml\n',
            'Info.plist': '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>SUFeedURL</key><string>$(SPARKLE_FEED_URL)</string></dict></plist>',
            'Debug.entitlements': '',
            'Signing/Release.entitlements': '',
            'Viewer.xctestplan': '{"testTargets":[{"target":{"containerPath":"container:Viewer.xcodeproj","identifier":"ViewerTests"}}]}',
            'Performance.xctestplan': '{}',
            'Apps.xcworkspace/contents.xcworkspacedata': '<?xml version="1.0" encoding="UTF-8"?><Workspace version="1.0"><FileRef location="group:Viewer.xcodeproj"/></Workspace>',
        });

        const report = await Runtime(XcodeProject.analyze(workspace.root, ['Viewer.xcodeproj/project.xcproj', 'Apps.xcworkspace/contents.xcworkspacedata']));
        const [viewer, apps] = report.containers;

        expect({
            failures: report.failures,
            viewerInputs: viewer?.inputs,
            viewerProjects: viewer?.projects,
            viewerProducts: viewer?.products,
            viewerBuildFiles: viewer?.buildFiles,
            viewerArchive: viewer?.schemes[0]?.archive,
            viewerPlans: viewer?.schemes[0]?.plans,
            appsProjects: apps?.projects,
        }).toStrictEqual({
            failures: {},
            viewerInputs: ['Configs/Base.xcconfig', 'Configs/Shared.xcconfig', 'Debug.entitlements', 'Info.plist', 'Performance.xctestplan', 'Signing/Release.entitlements', 'Viewer.xctestplan'],
            viewerProjects: ['Core', 'Unlinked'],
            viewerProducts: { Core: ['CoreKit'], Unlinked: [] },
            viewerBuildFiles: ['Sources'],
            viewerArchive: { configuration: 'Release', feed: 'https://updates.example.com/Viewer/appcast.xml' },
            viewerPlans: [
                { name: 'Viewer', default: true },
                { name: 'Performance', default: false },
            ],
            appsProjects: ['Viewer.xcodeproj'],
        });
    });

    it('reports failures for missing base configs, unresolved macros, invalid Info.plist, and undecodable project.xcproj', async ({ workspace }) => {
        workspace.write({
            'MissingConfig.xcodeproj/project.xcproj': projectText({ configurations: '{ "name": "Debug", "file": "Configs/Base.xcconfig" }, "Release"', files: CONFIG_GROUP }),
            'Unresolved.xcodeproj/project.xcproj': projectText({ settings: '"INFOPLIST_FILE": "$(PLATFORM_DIR)/Info.plist"' }),
            'BadPlist.xcodeproj/project.xcproj': projectText({ settings: '"INFOPLIST_FILE": "$(SRCROOT)/BadInfo.plist"' }),
            'BadInfo.plist': 'not xml at all',
            'Broken.xcodeproj/project.xcproj': 'not json at all',
        });

        const report = await Runtime(XcodeProject.analyze(workspace.root, ['MissingConfig.xcodeproj/project.xcproj', 'Unresolved.xcodeproj/project.xcproj', 'BadPlist.xcodeproj/project.xcproj', 'Broken.xcodeproj/project.xcproj']));

        expect({
            containers: report.containers,
            missingConfig: report.failures['MissingConfig.xcodeproj'],
            unresolved: report.failures['Unresolved.xcodeproj'],
        }).toStrictEqual({
            containers: [],
            missingConfig: 'MissingConfig.xcodeproj missing project baseConfigurationReference: Configs/Base.xcconfig',
            unresolved: 'Unresolved.xcodeproj missing target Viewer INFOPLIST_FILE resolves to nothing',
        });
        expect(report.failures['BadPlist.xcodeproj']).toMatch(/^BadInfo\.plist undecodable /u);
        expect(report.failures['Broken.xcodeproj']).toMatch(/^Broken\.xcodeproj undecodable /u);
    });

    it('respects SKIP_INSTALL[config=Release] and ArchiveAction buildConfiguration overrides', async ({ workspace }) => {
        workspace.write({
            'Skipped.xcodeproj/project.xcproj': projectText({ settings: '"SKIP_INSTALL[config=Release]": "YES"' }),
            'Skipped.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme': schemeText(),
            'DebugArchive.xcodeproj/project.xcproj': projectText({ settings: '"SKIP_INSTALL[config=Release]": "YES"' }),
            'DebugArchive.xcodeproj/xcshareddata/xcschemes/Viewer.xcscheme': schemeText('<ArchiveAction buildConfiguration="Debug" revealArchiveInOrganizer="YES"/>').replaceAll('Viewer.xcodeproj', 'DebugArchive.xcodeproj'),
        });

        const report = await Runtime(XcodeProject.analyze(workspace.root, ['Skipped.xcodeproj/project.xcproj', 'DebugArchive.xcodeproj/project.xcproj']));
        const byPath = new Map(report.containers.map((container) => [container.path, container.schemes[0]?.archive] as const));

        expect({ skipped: byPath.get('Skipped.xcodeproj'), debugArchive: byPath.get('DebugArchive.xcodeproj') }).toStrictEqual({
            skipped: undefined,
            debugArchive: { configuration: 'Debug' },
        });
    });
});
