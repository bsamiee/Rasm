import { Localized } from '@rasm/web-ui/localized';
import { Effect, Function, Number, Schema, Struct, UndefinedOr } from 'effect';
import { Component, Mount } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { Rendition } from '#/rendition';
import { Alt } from '#/view/alt';
import { LoadState } from '#/view/load-state';

// --- [VALUES] --------------------------------------------------------------------------

const PRIORITIES = {
    critical: { loading: undefined, fetchpriority: 'high', decoding: undefined },
    visible: { loading: undefined, fetchpriority: undefined, decoding: 'async' },
    deferred: { loading: 'lazy', fetchpriority: undefined, decoding: 'async' },
    hidden: { loading: 'lazy', fetchpriority: 'low', decoding: 'async' },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Priority = Schema.Literals(Struct.keys(PRIORITIES));

const Still = Schema.Struct({
    image: Schema.Struct(Struct.pick(MediaAsset.cases.image.fields, ['mime', 'width', 'height', 'dynamicRange', 'placeholder', 'color'])),
    src: Schema.String,
    sources: Schema.Array(Schema.Struct({ ...Struct.pick(Rendition.fields, ['width', 'mime']), src: Schema.String })),
    alt: Alt,
    focalPoint: Schema.optionalKey(Rendition.FocalPoint),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const source = ({ image, src, sources }: typeof Still.Type, pixels: number) =>
    sources.reduceRight(
        (best, candidate) => {
            const fits = best.width >= pixels ? Number.between(candidate.width, { minimum: pixels, maximum: best.width }) : candidate.width > best.width;
            return candidate.mime === image.mime && fits ? candidate : best;
        },
        { width: image.width, mime: image.mime, src },
    ).src;

const readSources = ({ image, src, sources }: typeof Still.Type) => {
    const original = { width: image.width, mime: image.mime, src };
    const srcset = (renditions: readonly (typeof original)[]) => Rendition.srcset(renditions, Struct.get('src'));
    const groups = Rendition.sources(sources).map(({ mime, renditions }) => ({ mime, srcset: srcset(mime === image.mime ? [...renditions, original] : renditions), media: undefined }));
    const hdr = image.dynamicRange?._tag === 'High' && groups.length > 0 ? [{ media: '(dynamic-range: high)', mime: image.mime, srcset: groups.find(({ mime }) => mime === image.mime)?.srcset ?? srcset([original]) }] : [];
    return { sources: [...hdr, ...groups], preloads: [...hdr, { ...(groups[0] ?? { mime: image.mime, srcset: undefined }), media: UndefinedOr.map(hdr[0], ({ media }) => `not all and ${media}`) }] };
};

const preload = (still: typeof Still.Type, { sizes, fetchpriority }: { readonly sizes: string; readonly fetchpriority: (typeof PRIORITIES)[typeof Priority.Type]['fetchpriority'] }) =>
    readSources(still).preloads.map(({ media, mime, srcset }) => HtmlHead.link({ rel: 'preload', as: 'image', href: still.src, type: mime, media, imagesrcset: srcset, imagesizes: srcset === undefined ? undefined : sizes, fetchpriority, key: `${mime} ${media ?? 'all'} ${still.src}` }));

const PictureLoad = Mount.make('PictureLoad', {}, (node: HTMLImageElement): Effect.Effect<typeof LoadState.Message.Type | Component.Noop> =>
    node.complete ? Effect.tryPromise({ try: () => node.decode(), catch: () => LoadState.Message.FailedLoad() }).pipe(Effect.match({ onFailure: Function.identity, onSuccess: () => LoadState.Message.Loaded() })) : Effect.succeed(Component.noop),
);

const ImageView = Html.component({
    name: 'Picture',
    props: Schema.Struct({ ...Still.fields, sizes: Schema.NonEmptyString, priority: Priority, retained: Schema.optionalKey(Schema.Boolean), failure: Schema.optionalKey(LoadState.Failure) }),
    model: LoadState,
    message: LoadState.Message,
    events: LoadState.Message,
    reads: Localized.reads,
}).make({
    init: () => LoadState.initial,
    onPropsChange: LoadState.reload(Struct.get('src')),
    update: ($, message) => $.evolve(LoadState.next($.model, message, $.props)).emit(message),
    subscriptions: ({ model }) => [LoadState.reconnected(model)],
    head: ({ props: { sizes, priority, ...still } }) => (priority === 'critical' ? preload(still, { sizes, fetchpriority: PRIORITIES[priority].fetchpriority }) : []),
    view: (h, { attempt, status }) => {
        const { image, src, alt, focalPoint, sizes, priority, failure } = h.props;
        const attributes = PRIORITIES[priority];
        const name = Alt.guards.Described(alt) ? alt.text : undefined;
        const sizesAttribute = attributes.loading === undefined ? sizes : `auto, ${sizes}`;
        return status === 'error'
            ? LoadState.failure(h, { kind: 'image', name, href: src, form: failure, extent: image, locale: h.reads.locale })
            : h.picture
                  .key(`${attempt}`)
                  .attrs({ class: 'part-root part-Picture-root', 'data-status': status })
                  .children(
                      ...readSources(h.props).sources.map(({ media, mime, srcset }) => h.source.attrs({ media, type: mime, srcset, sizes: sizesAttribute })),
                      h.img
                          .attrs({ src, alt: name ?? '', width: `${image.width}`, height: `${image.height}`, ...attributes })
                          .style({ '--media-object-position': focalPoint === undefined ? undefined : `${focalPoint.x * 100}% ${focalPoint.y * 100}%`, ...MediaAsset.placeholderStyle(status === 'loading' ? image : undefined) })
                          .on('load', LoadState.Message.Loaded())
                          .on('error', LoadState.Message.FailedLoad())
                          .onMount(PictureLoad()),
                  );
    },
});

const poster = <Msg>(h: Html.H<Msg>, still: typeof Still.Type | undefined, width: number | undefined) => (still === undefined || width === undefined ? undefined : h.div.attr('slot', 'poster').children(ImageView(h, { key: 'poster', props: { ...still, sizes: `${Math.ceil(width)}px`, priority: 'visible' } })));

const Picture = Object.assign(ImageView, { Priority, Still, preload, source, poster });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Picture };
