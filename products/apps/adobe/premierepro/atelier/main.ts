import { PremierePro } from '@rasm/premierepro/application';
import { UxpLink } from '@rasm/uxp/link';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Layer.provideMerge(UxpLink.layer(), PremierePro.layer)).pipe(Effect.runFork);
