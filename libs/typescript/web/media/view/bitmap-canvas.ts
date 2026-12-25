import { Cause, Effect, Equal, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { WebMediaError } from '#/errors';
import { DecodedImage } from '#/ingest/decoded-image';
import { Alt } from '#/view/alt';

// --- [TYPES] ---------------------------------------------------------------------------

const Source = Schema.Union([Schema.instanceOf(Blob), Schema.instanceOf(ArrayBuffer)]);

const Message = UiSchema.TaggedEnum({ Loaded: {}, FailedLoad: {}, Reloaded: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Rendering = Mount.makeStream('BitmapCanvasRendering', { args: { source: Source, subject: Schema.NonEmptyString } }, (node: HTMLCanvasElement, _args, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const context = yield* Effect.acquireRelease(Effect.mapError(Effect.fromNullishOr(node.getContext('bitmaprenderer')), WebMediaError.from({ _tag: 'Unsupported' }, 'bitmaprenderer')), (held) => Effect.sync(() => held.transferFromImageBitmap(null)));
            return Stream.switchMap(changes, ({ source, subject }) =>
                Stream.fromEffect(
                    DecodedImage.decode(source instanceof Blob ? source : new Blob([source]), subject).pipe(
                        Effect.flatMap(({ bitmap }) =>
                            Effect.try({
                                try: () => {
                                    Object.assign(node, { width: bitmap.width, height: bitmap.height } satisfies Partial<HTMLCanvasElement>);
                                    context.transferFromImageBitmap(bitmap);
                                    return Message.Loaded();
                                },
                                catch: WebMediaError.from({ _tag: 'Unreadable' }, subject),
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

const BitmapCanvas = Html.component({ name: 'BitmapCanvas', props: Schema.Struct({ source: Source, subject: Schema.NonEmptyString, alt: Alt }), model: Schema.Struct({ status: Schema.Literals(['pending', 'loaded', 'failed']) }), message: Message }).make({
    init: ({ props }) => {
        Equal.byReferenceUnsafe(props.source);
        return { status: 'pending' as const };
    },
    onPropsChange: (props, previous) => (Equal.byReferenceUnsafe(props.source) === previous.source && props.subject === previous.subject ? undefined : Message.Reloaded()),
    update: { Loaded: ($) => $.evolve({ status: 'loaded' }), FailedLoad: ($) => $.evolve({ status: 'failed' }), Reloaded: ($) => $.evolve({ status: 'pending' }) },
    view: (h, { status }) => {
        const { source, subject, alt } = h.props;
        return h.canvas.attrs({ 'data-bitmap-canvas': '', 'data-status': status, ...Alt.match(alt, { Decorative: (): Html.Attributes => ({ 'aria-hidden': 'true' }), Described: ({ text }): Html.Attributes => ({ role: 'img', 'aria-label': text }) }) }).onMount(Rendering({ source, subject }));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BitmapCanvas };
