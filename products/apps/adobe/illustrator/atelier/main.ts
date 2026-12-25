import { Illustrator } from '@rasm/illustrator/application';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Illustrator, { commands: { atelier: Effect.void } }).pipe(Effect.runFork);
