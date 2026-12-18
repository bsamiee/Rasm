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
        instructions: ['Rasad drives applications on this Mac that no dedicated MCP server claims: windows, dialogs, menus, documents, and scripting dictionaries. Use its tools for work in them in place of osascript and System Events.'],
        app: () => AutomationTools.layer().pipe(Layer.provideMerge(Layer.effect(ApplicationCatalog, ApplicationCatalog.make()))),
    }),
);
