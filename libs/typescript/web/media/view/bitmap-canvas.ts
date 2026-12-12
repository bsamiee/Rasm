import { Effect, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { MediaError } from '#/errors';
import { Encoder } from '#/ingest/encoder';
import { Load } from '#/view/media-load';
import { Picture } from '#/view/picture';

// --- [MODELS] --------------------------------------------------------------------------

const Source = Schema.Union([Schema.instanceOf(Blob), Schema.instanceOf(ArrayBuffer)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const Rendering = Mount.makeStream('BitmapCanvasRendering', { args: { source: Source, subject: Schema.NonEmptyString } }, (node: HTMLCanvasElement, _args, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const context = yield* Effect.acquireRelease(Effect.mapError(Effect.fromNullishOr(node.getContext('bitmaprenderer')), MediaError.from({ _tag: 'Unsupported' }, 'bitmaprenderer')), (held) => Effect.sync(() => held.transferFromImageBitmap(null)));
            return Stream.switchMap(changes, ({ source, subject }) =>
                Stream.fromEffect(
                    Encoder.decode(source instanceof Blob ? source : new Blob([source]), subject).pipe(
                        Effect.map((bitmap) => {
                            Object.assign(node, { width: bitmap.width, height: bitmap.height });
                            context.transferFromImageBitmap(bitmap);
                            return Load.Message.Loaded();
                        }),
                        Effect.scoped,
                        Effect.catch((error) => Effect.logWarning(error).pipe(Effect.andThen(Effect.sync(() => context.transferFromImageBitmap(null))), Effect.as(Load.Message.FailedLoad()))),
                    ),
                ),
            );
        }).pipe(Effect.catch((error) => Effect.logWarning(error).pipe(Effect.as(Stream.succeed(Load.Message.FailedLoad()))))),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const BitmapCanvas = Html.component({
    name: 'BitmapCanvas',
    props: Schema.Struct({ source: Source, subject: Schema.NonEmptyString, alt: Picture.Alt }),
    model: Load,
    message: Load.Message,
}).make({
    init: () => Load.initial,
    onPropsChange: (props, previous) => (props.subject === previous.subject && props.source === previous.source ? undefined : Load.Message.Reloaded()),
    update: Load.update,
    view: (h, { status }) => {
        const { source, subject, alt } = h.props;
        return h.canvas
            .attrs({
                'data-bitmap-canvas': '',
                'data-status': status,
                ...Picture.Alt.match(alt, {
                    Decorative: (): Html.Attributes => ({ 'aria-hidden': 'true' }),
                    Described: ({ text }): Html.Attributes => ({ role: 'img', 'aria-label': text }),
                }),
            })
            .onMount(Rendering({ source, subject }));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BitmapCanvas };
