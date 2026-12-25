import 'effect/schema/SchemaJITCompiler/enable';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { Cli } from '@rasm/mcp/cli.node';
import manifest from '#/package.json' with { type: 'json' };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Cli.run(AutomationToolkit.serve({ description: manifest.description, instructions: 'Rasad drives Mac applications outside the scope of dedicated MCP servers. Use applications to select a target and inspect to read its windows, dialogs, menus, and controls.', registrations: AutomationToolkit.layer() }));
