import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { AutomationTools } from '@rasm/automation-tools/toolkit';
import { Host } from '@rasm/darwin/host';
import { Job } from '@rasm/darwin/launchd';
import { UnifiedLog } from '@rasm/darwin/telemetry/log';
import { KernelStatistics } from '@rasm/darwin/telemetry/statistics';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Cli } from '@rasm/mcp/server/cli';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Duration, Effect, Layer, Option } from 'effect';
import { SecureRandom } from 'effect/crypto';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.gen(function* () {
    const { identifier, version, executable, address, descriptors, exitTimeout, preferences } = yield* Job;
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
        app: AutomationTools.layer().pipe(Layer.provideMerge(ApplicationCatalog.layer(ApplicationCatalog.fromInstallations)), Layer.provideMerge(application)),
        ending: ended,
    });
}).pipe(Effect.provide(Layer.provideMerge(Layer.mergeAll(Job.layer, Host.layer.pipe(Layer.provide(SecureRandom.layerWebCrypto)), UnifiedLog, KernelStatistics), layer)), runMain({ teardown: NodeTelemetry.teardown }));
