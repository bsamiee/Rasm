import { Cause, Effect, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { MediaError } from '#/errors';
import { Encoder } from '#/ingest/encoder';
import { Alt } from '#/view/alt';

// --- [MODELS] --------------------------------------------------------------------------

const Source = Schema.Union([Schema.instanceOf(Blob), Schema.instanceOf(ArrayBuffer)]);

const Message = UiSchema.TaggedEnum({ Loaded: {}, FailedLoad: {}, Reloaded: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Rendering = Mount.makeStream('BitmapCanvasRendering', { args: { source: Source, subject: Schema.NonEmptyString } }, (node: HTMLCanvasElement, _args, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const context = yield* Effect.acquireRelease(Effect.mapError(Effect.fromNullishOr(node.getContext('bitmaprenderer')), MediaError.from({ _tag: 'Unsupported' }, 'bitmaprenderer')), (held) => Effect.sync(() => held.transferFromImageBitmap(null)));
            return Stream.switchMap(changes, ({ source, subject }) =>
                Stream.fromEffect(
                    Encoder.decode(source instanceof Blob ? source : new Blob([source]), subject).pipe(
                        Effect.flatMap((bitmap) =>
                            Effect.try({
                                try: () => {
                                    node.width = bitmap.width;
                                    node.height = bitmap.height;
                                    context.transferFromImageBitmap(bitmap);
                                    return Message.Loaded();
                                },
                                catch: MediaError.from({ _tag: 'Unreadable' }, subject),
                            }),
                        ),
                        Effect.scoped,
                        Effect.catch((error) => error.pipe(Cause.fail, Effect.logWarning, Effect.andThen(Effect.sync(() => context.transferFromImageBitmap(null))), Effect.as(Message.FailedLoad()))),
                    ),
                ),
            );
        }).pipe(Effect.catch((error) => error.pipe(Cause.fail, Effect.logWarning, Effect.as(Stream.succeed(Message.FailedLoad()))))),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const BitmapCanvas = Html.component({
    name: 'BitmapCanvas',
    props: Schema.Struct({ source: Source, subject: Schema.NonEmptyString, alt: Alt }),
    model: Schema.Struct({ status: Schema.Literals(['pending', 'loaded', 'failed']) }),
    message: Message,
}).make({
    init: () => ({ status: 'pending' as const }),
    onPropsChange: (props, previous) => (props.subject === previous.subject && props.source === previous.source ? undefined : Message.Reloaded()),
    update: {
        Loaded: ($) => $.evolve({ status: 'loaded' }),
        FailedLoad: ($) => $.evolve({ status: 'failed' }),
        Reloaded: ($) => $.evolve({ status: 'pending' }),
    },
    view: (h, { status }) => {
        const { source, subject, alt } = h.props;
        return h.canvas
            .attrs({
                'data-bitmap-canvas': '',
                'data-status': status,
                ...Alt.match(alt, {
                    Decorative: (): Html.Attributes => ({ 'aria-hidden': 'true' }),
                    Described: ({ text }): Html.Attributes => ({ role: 'img', 'aria-label': text }),
                }),
            })
            .onMount(Rendering({ source, subject }));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BitmapCanvas };
