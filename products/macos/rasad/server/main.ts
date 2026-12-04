import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { ApplicationTools } from '@rasm/application-tools/toolkit';
import { Job } from '@rasm/darwin/launchd';
import { DarwinTelemetry } from '@rasm/darwin/telemetry';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { AutomationClient } from '@rasm/macos-automation/client';
import { serve } from '@rasm/mcp/cli';
import { teardown } from '@rasm/telemetry/node';
import { Duration, Effect, Layer, Option } from 'effect';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.gen(function* () {
    const { identifier, version, address, descriptors, exitTimeout, preferences } = yield* Job;
    const exitWindow = Option.map(exitTimeout, Duration.divideUnsafe(2));
    const { layer: application, ended } = yield* AutomationClient.fromBundle(exitWindow);
    return yield* serve(
        { description: manifest.description, version, identifier },
        {
            instructions: ['Rasad drives applications on this Mac that no dedicated MCP server claims: windows, dialogs, menus, documents, and scripting dictionaries. Use its tools for work in them in place of osascript and System Events.'],
            settings: ApplicationTools.settings,
        },
        { address, descriptors, gracefulShutdownTimeout: exitWindow, provider: preferences },
        ApplicationTools.layer().pipe(Layer.provideMerge(ApplicationCatalog.layer(ApplicationCatalog.fromInstallations)), Layer.provideMerge(application)),
        ended,
    );
}).pipe(Effect.provide(Layer.provideMerge(Layer.merge(Job.layer, DarwinTelemetry.layer), layer)), runMain({ teardown }));
