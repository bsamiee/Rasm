import { Effect, Queue, Schema, Stream, Struct } from 'effect';
import { SwitchError } from '#/error';
import varaq from '#/package.json' with { type: 'json' };

// --- [MODELS] --------------------------------------------------------------------------

const Hex = Schema.String.check(Schema.isPattern(/^#[\da-f]{6}$/iu));

class Colors extends Schema.Opaque<Colors>()(Schema.Struct({ accent: Hex.pipe(Schema.withDecodingDefaultKey(Effect.succeed('#80FFEA'))), seed: Hex.pipe(Schema.withDecodingDefaultKey(Effect.succeed(varaq.config.brand))) })) {
    static readonly #synced = <A>(call: (area: chrome.storage.StorageArea) => Promise<A>): Effect.Effect<A, SwitchError> => Effect.tryPromise({ try: () => call(browser.storage.sync), catch: SwitchError.of({ _tag: 'Gone' }, 'stored colors') });
    static readonly stored: Effect.Effect<Colors, SwitchError | Schema.SchemaError> = Colors.#synced((area) => area.get(Struct.keys(Colors.fields))).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Colors)));
    static readonly changes: Stream.Stream<Colors, SwitchError | Schema.SchemaError> = Stream.callback<void>((queue) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const changed = () => {
                    Queue.offerUnsafe(queue, undefined);
                };
                browser.storage.sync.onChanged.addListener(changed);
                changed();
                return changed;
            }),
            (changed) => Effect.sync(() => browser.storage.sync.onChanged.removeListener(changed)),
        ),
    ).pipe(Stream.mapEffect(() => Colors.stored));
    static readonly choose = (chosen: Partial<Colors>): Effect.Effect<void, SwitchError> => Colors.#synced((area) => area.set(chosen));
    static readonly reset: Effect.Effect<void, SwitchError> = Colors.#synced((area) => area.remove(Struct.keys(Colors.fields)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Colors };
