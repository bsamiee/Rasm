import { AfterEffects } from '@rasm/aftereffects/application';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(AfterEffects).pipe(Effect.runFork);
