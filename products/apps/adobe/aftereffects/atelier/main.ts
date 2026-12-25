import { AfterEffects } from '@rasm/aftereffects/application';
import { AfterEffectsInterface } from '@rasm/aftereffects/interface';
import { UxpLink } from '@rasm/uxp/link';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Layer.provideMerge(UxpLink.layer({ protocols: [AfterEffectsInterface.protocol()] }), AfterEffects.layer)).pipe(Effect.runFork);
