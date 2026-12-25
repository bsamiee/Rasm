import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Effect, Function, Option, Schema, Struct } from 'effect';
import { Component, Mount } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { Rendition } from '#/rendition';
import { Alt } from '#/view/alt';
import { Load } from '#/view/media-load';

// --- [VALUES] --------------------------------------------------------------------------

const loads = {
    critical: { lazy: false, fetchpriority: 'high', decoding: undefined, preload: true },
    visible: { lazy: false, fetchpriority: undefined, decoding: 'async', preload: false },
    deferred: { lazy: true, fetchpriority: undefined, decoding: 'async', preload: false },
    hidden: { lazy: true, fetchpriority: 'low', decoding: 'async', preload: false },
} as const satisfies Record<string, { readonly lazy: boolean; readonly fetchpriority: 'high' | 'low' | undefined; readonly decoding: 'async' | undefined; readonly preload: boolean }>;

// --- [TYPES] ---------------------------------------------------------------------------

const Priority = Schema.Literals(Struct.keys(loads));

const Still = Schema.Struct({
    image: Schema.Struct(Struct.pick(MediaAsset.cases.image.fields, ['mime', 'width', 'height', 'dynamicRange', 'placeholder', 'color'])),
    src: Schema.String,
    sources: Schema.Array(Schema.Struct({ ...Struct.pick(Rendition.fields, ['width', 'mime']), src: Schema.String })),
    alt: Alt,
    focalPoint: Schema.optionalKey(Rendition.FocalPoint),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const sourced = ({ image, src, sources }: typeof Still.Type) => {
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
    sourced(still).preloads.map(({ media, mime, srcset }) => HtmlHead.link({ rel: 'preload', as: 'image', href: still.src, type: mime, media, imagesrcset: srcset, imagesizes: srcset === undefined ? undefined : sizes, fetchpriority, key: `${mime} ${media ?? 'all'} ${still.src}` }));

const Settled = Mount.make('PictureSettled', {}, (node: HTMLImageElement) =>
    Effect.succeed(node).pipe(
        Effect.filterOrFail(Struct.get('complete'), () => Component.noop),
        Effect.andThen(Effect.tryPromise({ try: () => node.decode(), catch: () => Load.Message.FailedLoad() })),
        Effect.match({ onFailure: Function.identity, onSuccess: () => Load.Message.Loaded() }),
    ),
);

const Picture = Object.assign(
    Html.component({ name: 'MediaPicture', props: Schema.Struct({ ...Still.fields, sizes: Schema.NonEmptyString, priority: Priority, retained: Schema.optionalKey(Schema.Boolean) }), model: Load, message: Load.Message, events: Load.Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
        init: () => Load.initial,
        onPropsChange: Load.reload(Struct.get('src')),
        update: ($, message) => $.evolve(Load.next($.model, message, $.props)).emit(message),
        subscriptions: ({ model }) => [Load.reconnected(model)],
        head: ({ props: { sizes, priority, ...still } }) => (loads[priority].preload ? preload(still, { sizes, fetchpriority: loads[priority].fetchpriority }) : []),
        view: (h, { attempt, status }) => {
            const { image, src, alt, focalPoint, sizes, priority } = h.props;
            const { lazy, fetchpriority, decoding } = loads[priority];
            const pending = status === 'pending';
            const name = Alt.guards.Described(alt) ? alt.text : undefined;
            const sized = lazy ? `auto, ${sizes}` : sizes;
            return status === 'failed'
                ? Load.failure(h, { kind: 'image', name, href: src, extent: image, locale: h.reads.locale })
                : h.picture
                      .key(`${attempt}`)
                      .attrs({ 'data-media-picture': '', 'data-status': status })
                      .children(
                          ...sourced(h.props).sources.map(({ media, mime, srcset }) => h.source.attrs({ media, type: mime, srcset, sizes: sized })),
                          h.img
                              .attrs({ src, alt: name ?? '', width: `${image.width}`, height: `${image.height}`, loading: lazy ? 'lazy' : undefined, fetchpriority, decoding })
                              .style({ '--media-focus': focalPoint === undefined ? undefined : `${focalPoint.x * 100}% ${focalPoint.y * 100}%`, '--media-color': pending ? image.color : undefined, '--media-placeholder': pending && image.placeholder !== undefined ? `url("${image.placeholder.dataUrl()}")` : undefined })
                              .on('load', Load.Message.Loaded())
                              .on('error', Load.Message.FailedLoad())
                              .onMount(Settled()),
                      );
        },
    }),
    { Priority, Still, preload },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Picture };
