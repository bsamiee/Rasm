import { Array, Duration, Effect, Match, Option, Schema, type Types } from 'effect';
import { MediaAsset } from '#/asset';
import { MediaError } from '#/errors';
import { Encoder } from '#/ingest/encoder';
import { Rendition } from '#/rendition';

// --- [OPERATIONS] ----------------------------------------------------------------------

const element = <K extends 'audio' | 'video', A>(tag: K, file: File, read: (node: HTMLElementTagNameMap[K]) => Option.Option<A>): Effect.Effect<A, MediaError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const unreadable = MediaError.of({ _tag: 'Unreadable' }, file.name);
            const url = yield* Effect.acquireRelease(
                Effect.sync(() => URL.createObjectURL(file)),
                (created) => Effect.sync(() => URL.revokeObjectURL(created)),
            );
            const node = yield* Effect.acquireRelease(
                Effect.sync(() => Object.assign(document.createElement(tag), { preload: 'metadata' })),
                (opened) =>
                    Effect.sync(() => {
                        opened.removeAttribute('src');
                        opened.load();
                    }),
            );
            return yield* Effect.callback<A, MediaError>((resume, signal) => {
                const options = { once: true, signal };
                node.addEventListener('loadedmetadata', () => resume(read(node).pipe(Effect.fromOption(unreadable))), options);
                node.addEventListener('error', () => resume(unreadable(node.error)), options);
                node.setAttribute('src', url);
            });
        }),
    );

const probe = Effect.fn('probe')(function* (file: File, { ladder, concurrency }: { readonly ladder: typeof Rendition.Ladder.Type; readonly concurrency: Types.Concurrency }) {
    return yield* Match.value(file.type).pipe(
        Match.when(Schema.is(MediaAsset.cases.image.fields.mime), (mime) =>
            Effect.gen(function* () {
                const source = yield* Encoder.decode(file, file.name);
                const encoded = yield* Effect.forEach(
                    Array.cartesianWith(ladder.formats, Rendition.widths(ladder, source.width), (format, width) => ({ ...format, width, subject: file.name })).filter((target) => target.mime !== mime || target.width < source.width),
                    (target) => Encoder.encode(source, target),
                    { concurrency },
                );
                const kept = encoded.filter(({ blob }) => blob.size < file.size);
                return { asset: MediaAsset.cases.image.make({ mime, width: source.width, height: source.height, renditions: kept.map(({ rendition }) => rendition) }), encoded: kept };
            }).pipe(Effect.scoped),
        ),
        Match.when(Schema.is(MediaAsset.cases.video.fields.mime), (mime) =>
            element('video', file, (node) =>
                Option.liftPredicate(node, (el) => el.videoWidth > 0 && el.videoHeight > 0 && Number.isFinite(el.duration) && el.duration > 0).pipe(
                    Option.map((el) => ({ asset: MediaAsset.cases.video.make({ mime, width: el.videoWidth, height: el.videoHeight, duration: Duration.seconds(el.duration), codecs: [], poster: [] }), encoded: [] })),
                ),
            ),
        ),
        Match.when(Schema.is(MediaAsset.cases.audio.fields.mime), (mime) =>
            element('audio', file, (node) => Option.liftPredicate(node.duration, (seconds) => Number.isFinite(seconds) && seconds > 0).pipe(Option.map((seconds) => ({ asset: MediaAsset.cases.audio.make({ mime, duration: Duration.seconds(seconds), codecs: [], peaks: new Uint8Array() }), encoded: [] })))),
        ),
        Match.orElse(() => MediaError.of({ _tag: 'Unsupported' }, file.name)()),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { probe };
