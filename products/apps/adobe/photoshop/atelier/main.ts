import { Photoshop } from '@rasm/photoshop/application';
import { PhotoshopInterface } from '@rasm/photoshop/interface';
import { UxpLink } from '@rasm/uxp/link';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Layer.provideMerge(UxpLink.layer({ protocols: [PhotoshopInterface.protocol()] }), Photoshop.layer)).pipe(Effect.runFork);
