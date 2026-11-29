import { Unmatched } from '@rasm/search/unmatched';
import { HostError } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import type { Render } from '@rasm/uxp/requests';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { Illustrator } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const Rect = Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]);
const Bounded = Schema.Struct({ visibleBounds: Rect });
const Artboard = Schema.Struct({ artboardRect: Rect });

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fnUntraced(function* ({ target }: Render, written: File) {
    const { containment, ImageCaptureOptions } = yield* Illustrator;
    const [found, first] = yield* Effect.all([Specifier.locate(containment, target), Specifier.locate(containment, { steps: Array.take(target.steps, 1) })]);
    const bounds = Option.orElse(Option.map(Schema.decodeUnknownOption(Artboard)(found), Struct.get('artboardRect')), () => Option.map(Schema.decodeUnknownOption(Bounded)(found), Struct.get('visibleBounds')));
    const unmatched = () => Unmatched.of({ subject: 'document, artboard, or page item', query: Option.some(target.path) });
    const [document, clipBounds] = yield* Effect.all([Effect.fromOption(Schema.decodeUnknownOption(Illustrator.Document)(first), unmatched), Effect.fromOption(bounds, unmatched)]);
    yield* Effect.try({
        try: () => document.imageCapture(written, clipBounds, new ImageCaptureOptions({ resolution: 72, transparency: true, antiAliasing: true })),
        catch: HostError.refused(`imageCapture of ${clipBounds.join(' ')} to ${written.nativePath}`),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
