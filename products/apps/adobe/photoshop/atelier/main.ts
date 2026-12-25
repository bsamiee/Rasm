import { Photoshop } from '@rasm/photoshop/application';
import { PhotoshopInterface } from '@rasm/photoshop/interface';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Photoshop, { interface: PhotoshopInterface }).pipe(Effect.runFork);
