import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Target } from '@rasm/application-tools/target';
import { ApplicationTools } from '@rasm/application-tools/toolkit';
import { Darwin } from '@rasm/darwin';
import { Job } from '@rasm/launchd';
import { Installed } from '@rasm/macos-automation/application/installed';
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
            instructions: ['Rasad drives the applications installed on this Mac that no dedicated MCP server claims: their windows, dialogs, menus, documents, and scripting dictionaries. Use its tools for any work in one of them in place of osascript or System Events.'],
            settings: ApplicationTools.settings,
        },
        { address, descriptors, gracefulShutdownTimeout: exitWindow, provider: preferences },
        ApplicationTools.layer().pipe(Layer.provide(Target.layer), Layer.provideMerge(Installed.layer(Installed.fromInstallations)), Layer.provideMerge(application)),
        ended,
    );
}).pipe(Effect.provide(Layer.provideMerge(Layer.merge(Job.layer, Darwin.layerTelemetry), layer)), runMain({ teardown }));
