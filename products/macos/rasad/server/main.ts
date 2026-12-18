import 'effect/schema/SchemaJITCompiler/enable';
import { AutomationTools } from '@rasm/automation-tools/toolkit';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Cli } from '@rasm/mcp/cli.node';
import { Layer } from 'effect';
import manifest from '#/package.json' with { type: 'json' };

// --- [COMPOSITION] ---------------------------------------------------------------------

Cli.run(
    AutomationTools.serve({
        description: manifest.description,
        instructions: [
            'Rasad drives Mac applications outside the scope of dedicated MCP servers. Use applications to select a target and inspect to read its windows, dialogs, menus, and controls.',
            'Use view for a custom canvas or viewport. Pass the returned image ID as space when inspecting or acting on a pixel. Set button to none to hover and use path for a drag.',
        ],
        app: () => AutomationTools.layer().pipe(Layer.provideMerge(Layer.effect(ApplicationCatalog, ApplicationCatalog.make()))),
    }),
);
