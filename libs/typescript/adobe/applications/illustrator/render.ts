import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option, Schema } from 'effect';
import { Illustrator } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const Rect = Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]);
const decodeBounds = Schema.decodeUnknownOption(Schema.Union([Schema.Struct({ bounds: Rect }).pipe(Schema.encodeKeys({ bounds: 'artboardRect' })), Schema.Struct({ bounds: Rect }).pipe(Schema.encodeKeys({ bounds: 'visibleBounds' }))]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDocument = Schema.decodeUnknownOption(Illustrator.Document);
const render = Effect.fnUntraced(function* (target: Specifier, written: File) {
    const { containment, ImageCaptureOptions } = yield* Illustrator;
    const [found, first] = yield* Effect.all([containment.resolve(target), containment.resolve(Specifier.make({ steps: Array.take(target.steps, 1) }))]);
    const unmatched = () => SearchError.of({ subject: 'document, artboard, or page item', query: Option.some(target.path) });
    const [document, { bounds }] = yield* Effect.all([Effect.fromOption(decodeDocument(first), unmatched), Effect.fromOption(decodeBounds(found), unmatched)]);
    yield* Effect.try({
        try: () => document.imageCapture(written, bounds, new ImageCaptureOptions({ resolution: 72, transparency: true, antiAliasing: true })),
        catch: ObjectModelError.refused(`imageCapture of ${bounds.join(' ')} to ${written.nativePath}`),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
