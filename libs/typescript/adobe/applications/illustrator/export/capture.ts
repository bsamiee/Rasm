import { HostError } from '@rasm/object-model/host-error';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option, Schema } from 'effect';
import { Illustrator } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const Rect = Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]);
const Bounds = Schema.Union([Schema.Struct({ bounds: Rect }).pipe(Schema.encodeKeys({ bounds: 'artboardRect' })), Schema.Struct({ bounds: Rect }).pipe(Schema.encodeKeys({ bounds: 'visibleBounds' }))]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fnUntraced(function* (target: Specifier, written: File) {
    const { containment, ImageCaptureOptions } = yield* Illustrator;
    const [found, first] = yield* Effect.all([containment.resolve(target), containment.resolve(Specifier.make({ steps: Array.take(target.steps, 1) }))]);
    const unmatched = () => Unmatched.of({ subject: 'document, artboard, or page item', query: Option.some(target.path) });
    const [document, { bounds }] = yield* Effect.all([Effect.fromOption(Schema.decodeUnknownOption(Illustrator.Document)(first), unmatched), Effect.fromOption(Schema.decodeUnknownOption(Bounds)(found), unmatched)]);
    yield* Effect.try({
        try: () => document.imageCapture(written, bounds, new ImageCaptureOptions({ resolution: 72, transparency: true, antiAliasing: true })),
        catch: HostError.refused(`imageCapture of ${bounds.join(' ')} to ${written.nativePath}`),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
