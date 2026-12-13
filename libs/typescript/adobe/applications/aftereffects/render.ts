import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Effect, Option, Schema } from 'effect';
import { AfterEffects } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const decodeComposition = Schema.decodeUnknownEffect(HostObject({ time: Schema.Finite, resolutionFactor: Schema.Tuple([Schema.Int, Schema.Int]), saveFrameToPng: HostObject.Callable }));
const decodeDeferred = Schema.decodeUnknownEffect(HostObject({ wait: HostObject.Callable }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fnUntraced(function* (target: Specifier, written: File) {
    const { containment, CompItem } = yield* AfterEffects;
    const found = yield* containment.resolve(target);
    const composition = yield* Effect.mapError(decodeComposition(found), () => SearchError.of({ subject: CompItem.name, query: Option.some(target.path) }));
    yield* UxpHost.preserve(composition, { resolutionFactor: [1, 1] });
    const deferred = yield* Effect.try({ try: (): unknown => composition.saveFrameToPng(composition.time, written.nativePath), catch: ObjectModelError.refused(`saveFrameToPng to ${written.nativePath}`) }).pipe(
        Effect.flatMap((value) => Effect.mapError(decodeDeferred(value), ObjectModelError.refused(`saveFrameToPng ${written.nativePath}`))),
    );
    yield* Effect.try({ try: () => deferred.wait(), catch: ObjectModelError.refused(`wait of saveFrameToPng to ${written.nativePath}`) });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
