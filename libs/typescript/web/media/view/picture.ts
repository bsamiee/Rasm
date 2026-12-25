import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Effect, Function, Option, Schema, Struct } from 'effect';
import { Component, Mount } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { Rendition } from '#/rendition';
import { Alt } from '#/view/alt';
import { LoadState } from '#/view/load-state';

// --- [VALUES] --------------------------------------------------------------------------

const priorities = {
    critical: { lazy: false, fetchpriority: 'high', decoding: undefined, preload: true },
    visible: { lazy: false, fetchpriority: undefined, decoding: 'async', preload: false },
    deferred: { lazy: true, fetchpriority: undefined, decoding: 'async', preload: false },
    hidden: { lazy: true, fetchpriority: 'low', decoding: 'async', preload: false },
} as const satisfies Record<string, { readonly lazy: boolean; readonly fetchpriority: 'high' | 'low' | undefined; readonly decoding: 'async' | undefined; readonly preload: boolean }>;

// --- [TYPES] ---------------------------------------------------------------------------

const Priority = Schema.Literals(Struct.keys(priorities));

const Still = Schema.Struct({
    image: Schema.Struct(Struct.pick(MediaAsset.cases.image.fields, ['mime', 'width', 'height', 'dynamicRange', 'placeholder', 'color'])),
    src: Schema.String,
    sources: Schema.Array(Schema.Struct({ ...Struct.pick(Rendition.fields, ['width', 'mime']), src: Schema.String })),
    alt: Alt,
    focalPoint: Schema.optionalKey(Rendition.FocalPoint),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readSources = ({ image, src, sources }: typeof Still.Type) => {
    const original = { width: image.width, mime: image.mime, src };
    const srcset = (renditions: readonly (typeof original)[]) => Rendition.srcset(renditions, Struct.get('src'));
    const groups = Rendition.sources(sources).map(({ mime, renditions }) => ({ mime, srcset: srcset(mime === image.mime ? [...renditions, original] : renditions), media: undefined }));
    const hdr = Option.fromUndefinedOr(image.dynamicRange).pipe(
        Option.filter((range) => groups.length > 0 && MediaAsset.cases.image.fields.dynamicRange.schema.guards.High(range)),
        Option.map(() => ({ media: '(dynamic-range: high)', mime: image.mime, srcset: groups.find(({ mime }) => mime === image.mime)?.srcset ?? srcset([original]) })),
    );
    const hdrSources = Option.toArray(hdr);
    return {
        sources: [...hdrSources, ...groups],
        preloads: [
            ...hdrSources,
            {
                ...Option.getOrElse(Array.head(groups), () => ({ mime: image.mime, srcset: undefined })),
                media: hdr.pipe(
                    Option.map(({ media }) => `not all and ${media}`),
                    Option.getOrUndefined,
                ),
            },
        ],
    };
};

const preload = (still: typeof Still.Type, { sizes, fetchpriority }: { readonly sizes: string; readonly fetchpriority: 'high' | 'low' | undefined }) =>
    readSources(still).preloads.map(({ media, mime, srcset }) => HtmlHead.link({ rel: 'preload', as: 'image', href: still.src, type: mime, media, imagesrcset: srcset, imagesizes: srcset === undefined ? undefined : sizes, fetchpriority, key: `${mime} ${media ?? 'all'} ${still.src}` }));

const PictureLoad = Mount.make('PictureLoad', {}, (node: HTMLImageElement) =>
    Effect.succeed(node).pipe(
        Effect.filterOrFail(Struct.get('complete'), () => Component.noop),
        Effect.andThen(Effect.tryPromise({ try: () => node.decode(), catch: () => LoadState.Message.FailedLoad() })),
        Effect.match({ onFailure: Function.identity, onSuccess: () => LoadState.Message.Loaded() }),
    ),
);

const Picture = Object.assign(
    Html.component({
        name: 'Picture',
        props: Schema.Struct({ ...Still.fields, sizes: Schema.NonEmptyString, priority: Priority, retained: Schema.optionalKey(Schema.Boolean), failure: Schema.optionalKey(LoadState.Failure) }),
        model: LoadState,
        message: LoadState.Message,
        events: LoadState.Message,
        reads: { locale: { provider: LocaleProvider, optional: true } },
    }).make({
        init: () => LoadState.initial,
        onPropsChange: LoadState.reload(Struct.get('src')),
        update: ($, message) => $.evolve(LoadState.next($.model, message, $.props)).emit(message),
        subscriptions: ({ model }) => [LoadState.reconnected(model)],
        head: ({ props: { sizes, priority, ...still } }) => (priorities[priority].preload ? preload(still, { sizes, fetchpriority: priorities[priority].fetchpriority }) : []),
        view: (h, { attempt, status }) => {
            const { image, src, alt, focalPoint, sizes, priority, failure } = h.props;
            const { lazy, fetchpriority, decoding } = priorities[priority];
            const loading = status === 'loading';
            const name = Alt.guards.Described(alt) ? alt.text : undefined;
            const sizesAttribute = lazy ? `auto, ${sizes}` : sizes;
            return status === 'error'
                ? LoadState.failure(h, { kind: 'image', name, href: src, form: failure, extent: image, locale: h.reads.locale })
                : h.picture
                      .key(`${attempt}`)
                      .attrs({ class: 'part-root part-Picture-root', 'data-status': status })
                      .children(
                          ...readSources(h.props).sources.map(({ media, mime, srcset }) => h.source.attrs({ media, type: mime, srcset, sizes: sizesAttribute })),
                          h.img
                              .attrs({ src, alt: name ?? '', width: `${image.width}`, height: `${image.height}`, loading: lazy ? 'lazy' : undefined, fetchpriority, decoding })
                              .style({
                                  '--media-object-position': focalPoint === undefined ? undefined : `${focalPoint.x * 100}% ${focalPoint.y * 100}%`,
                                  '--media-color': loading ? image.color : undefined,
                                  '--media-placeholder': loading && image.placeholder !== undefined ? `url("${image.placeholder.dataUrl()}")` : undefined,
                              })
                              .on('load', LoadState.Message.Loaded())
                              .on('error', LoadState.Message.FailedLoad())
                              .onMount(PictureLoad()),
                      );
        },
    }),
    { Priority, Still, preload },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Picture };
