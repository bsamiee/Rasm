import { HostError } from '@rasm/object-model/host-error';
import { HostObject } from '@rasm/object-model/host-object';
import type { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import { UxpHost } from '@rasm/uxp/plugin';
import type { File } from 'adobe:uxp';
import { Effect, Option, Schema } from 'effect';
import { AfterEffects } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const Composition = HostObject({ time: Schema.Finite, resolutionFactor: Schema.Tuple([Schema.Int, Schema.Int]), saveFrameToPng: HostObject.Callable });
const Deferred = HostObject({ wait: HostObject.Callable });

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fnUntraced(function* (target: Specifier, written: File) {
    const { containment, CompItem } = yield* AfterEffects;
    const found = yield* containment.resolve(target);
    const composition = yield* Effect.mapError(Schema.decodeUnknownEffect(Composition)(found), () => Unmatched.of({ subject: CompItem.name, query: Option.some(target.path) }));
    yield* UxpHost.preserve(composition, { resolutionFactor: [1, 1] });
    const deferred = yield* Effect.try({ try: (): unknown => composition.saveFrameToPng(composition.time, written.nativePath), catch: HostError.refused(`saveFrameToPng to ${written.nativePath}`) }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Deferred)));
    yield* Effect.try({ try: () => deferred.wait(), catch: HostError.refused(`wait of saveFrameToPng to ${written.nativePath}`) });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
