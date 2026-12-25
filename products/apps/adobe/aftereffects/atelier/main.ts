import { AfterEffects } from '@rasm/aftereffects/application';
import { AfterEffectsInterface } from '@rasm/aftereffects/interface';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(AfterEffects, { interface: AfterEffectsInterface }).pipe(Effect.runFork);
