import 'effect/schema/SchemaJITCompiler/enable';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { AutomationTools } from '@rasm/automation-tools/toolkit';
import { hostLayer } from '@rasm/darwin/host';
import { Launchd, launchdLayer } from '@rasm/darwin/launchd';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { ApplicationCatalog, applicationCatalogLayer } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { Cli } from '@rasm/mcp/cli.node';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Duration, Effect, Layer, Option } from 'effect';
import { SecureRandom } from 'effect/crypto';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.gen(function* () {
    const { identifier, version, executable, address, descriptors, exitTimeout, preferences } = yield* Launchd;
    const exitWindow = Option.map(exitTimeout, Duration.divideUnsafe(2));
    const { layer: application, ended } = yield* AutomationClient.fromBundle(executable, exitWindow);
    return yield* Cli.serve({
        manifest: { description: manifest.description, version, identifier },
        instructions: ['Rasad drives applications on this Mac that no dedicated MCP server claims: windows, dialogs, menus, documents, and scripting dictionaries. Use its tools for work in them in place of osascript and System Events.'],
        settings: AutomationTools.settings,
        address,
        descriptors,
        gracefulShutdownTimeout: exitWindow,
        provider: preferences,
        app: AutomationTools.layer().pipe(Layer.provideMerge(applicationCatalogLayer(ApplicationCatalog.fromInstallations)), Layer.provideMerge(application)),
        ending: ended,
    });
}).pipe(Effect.provide(Layer.provideMerge(Layer.mergeAll(launchdLayer, hostLayer.pipe(Layer.provide(SecureRandom.layerWebCrypto)), UnifiedLog, KernelStatistics), layer)), runMain({ teardown: NodeTelemetry.teardown }));
