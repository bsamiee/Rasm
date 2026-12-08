import { Array, ByteSize, Effect, Option, Schema, type Scope } from 'effect';
import { MediaError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

class Ladder extends Schema.Class<Ladder, { readonly brand: unique symbol }>('Rendition.Ladder')({ minimumWidth: Schema.Finite.check(Schema.isGreaterThan(0)), ratio: Schema.Finite.check(Schema.isGreaterThan(1)) }) {
    widths(width: number): readonly number[] {
        return Array.unfold(Math.floor(width / this.ratio), (next) => (next >= this.minimumWidth ? Option.some([next, Math.floor(next / this.ratio)] as const) : Option.none()));
    }
}

class Rendition extends Schema.Class<Rendition, { readonly brand: unique symbol }>('Rendition')({
    width: Schema.Int.check(Schema.isGreaterThan(0)),
    height: Schema.Int.check(Schema.isGreaterThan(0)),
    mime: Schema.TemplateLiteral(['image/', Schema.String]),
    size: Schema.ByteSize,
}) {
    static readonly Ladder = Ladder;
    static readonly decode = (source: ImageBitmapSource, subject: string, options?: ImageBitmapOptions): Effect.Effect<ImageBitmap, MediaError, Scope.Scope> =>
        Effect.acquireRelease(Effect.tryPromise({ try: () => createImageBitmap(source, options), catch: MediaError.of({ _tag: 'Unreadable' }, subject) }), (opened) => Effect.sync(() => opened.close()));
    static readonly encode = Effect.fn('Rendition.encode')(function* (source: ImageBitmapSource, { width, subject, ...encoding }: ImageEncodeOptions & { readonly width: number; readonly subject: string }) {
        const unsupported = MediaError.of({ _tag: 'Unsupported' }, subject);
        const resized = yield* Rendition.decode(source, subject, { resizeWidth: width, resizeQuality: 'high' });
        const canvas = new OffscreenCanvas(resized.width, resized.height);
        const context = yield* Effect.mapError(Effect.fromNullishOr(canvas.getContext('bitmaprenderer')), unsupported);
        context.transferFromImageBitmap(resized);
        const blob = yield* Effect.tryPromise({ try: () => canvas.convertToBlob(encoding), catch: unsupported });
        const rendition = yield* Effect.mapError(Schema.decodeUnknownEffect(Rendition)({ width: canvas.width, height: canvas.height, mime: blob.type, size: ByteSize.bytes(blob.size) }), unsupported);
        return { rendition, blob };
    }, Effect.scoped);
    static readonly srcset = ({ width, renditions }: { readonly width: number; readonly renditions?: readonly { readonly width: number }[] | undefined }, url: (width?: number) => string): string | undefined =>
        renditions === undefined ? undefined : [...renditions.map((item) => `${url(item.width)} ${item.width}w`), `${url()} ${width}w`].join(', ');
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendition };
