import 'effect/schema/SchemaJITCompiler/enable';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { main } from '@rasm/process/main.node';
import manifest from '#/package.json' with { type: 'json' };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

main()(
    AutomationToolkit.serve({
        description: manifest.description,
        instructions: 'Set `action` to `open` in `applications` to select a target. Reuse the returned `handle`. Use `inspect` to read the interface. Pass an element reference as `at` in an `act` step or as `of` in `view`. When `applications` returns `drivenBy`, use the named server.',
        registrations: AutomationToolkit.layer(),
    }),
);
