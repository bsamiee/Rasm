import { Illustrator } from '@rasm/illustrator/application';
import { IllustratorInterface } from '@rasm/illustrator/interface';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Illustrator, { interface: IllustratorInterface, commands: { atelier: Effect.void } }).pipe(Effect.runFork);
