import { MediaEncoder } from '@rasm/mediaencoder/application';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(MediaEncoder).pipe(Effect.runFork);
