import 'effect/schema/SchemaJITCompiler/enable';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { main } from '@rasm/process/main.node';
import manifest from '#/package.json' with { type: 'json' };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

main()(
    AutomationToolkit.serve({
        description: manifest.description,
        instructions:
            'Use `applications` to list running apps. Set `action` to `open` with a listed instance ID to select that exact process, or with a name to allow launch. Use the server named by `drivenBy`. Reuse the returned `handle`. Pass an `inspect` reference as `at` in `act` or as `of` in `view`. An `early` reply leaves the call pending. Check later notices for its `finished` result before repeating a step.',
        registrations: AutomationToolkit.layer(),
    }),
);
