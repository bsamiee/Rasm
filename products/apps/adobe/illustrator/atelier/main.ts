import { Illustrator } from '@rasm/illustrator/application';
import { IllustratorInterface } from '@rasm/illustrator/interface';
import { UxpLink } from '@rasm/uxp/link';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Layer.provideMerge(UxpLink.layer({ protocols: [IllustratorInterface.protocol()] }), Illustrator.layer), { commands: { atelier: Effect.void } }).pipe(Effect.runFork);
