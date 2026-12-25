import { PremierePro } from '@rasm/premierepro/application';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(PremierePro).pipe(Effect.runFork);
