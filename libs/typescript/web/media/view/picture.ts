import { Messages } from '@rasm/web-ui/messages';
import { Array, Effect, Function, Option, Schema, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';
import { MediaAsset } from '#/asset';
import { Rendition } from '#/asset/rendition';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

const high = '(dynamic-range: high)';

const loads = {
    critical: { lazy: false, fetchpriority: 'high', decoding: undefined, preload: true },
    visible: { lazy: false, fetchpriority: undefined, decoding: 'async', preload: false },
    deferred: { lazy: true, fetchpriority: undefined, decoding: 'async', preload: false },
    hidden: { lazy: true, fetchpriority: 'low', decoding: 'async', preload: false },
} as const satisfies Record<string, { readonly lazy: boolean; readonly fetchpriority: 'high' | 'low' | undefined; readonly decoding: 'async' | undefined; readonly preload: boolean }>;

const messages = Messages.make(
    'en',
    { failed: 'Image failed to load', retry: 'Try again', original: 'Open original image' },
    {
        fa: { failed: 'بارگذاری تصویر انجام نشد', retry: 'تلاش دوباره', original: 'باز کردن تصویر اصلی' },
        ar: { failed: 'تعذّر تحميل الصورة', retry: 'إعادة المحاولة', original: 'فتح الصورة الأصلية' },
    },
);

// --- [MODELS] --------------------------------------------------------------------------

const Alt = Schema.TaggedUnion({ Decorative: {}, Described: { text: Schema.NonEmptyString } });

const Priority = Schema.Literals(Struct.keys(loads));

class Still extends Schema.Opaque<Still>()(
    Schema.Struct({
        image: Schema.Struct(Struct.pick(MediaAsset.cases.image.fields, ['mime', 'width', 'height', 'dynamicRange', 'placeholder', 'color'])),
        src: Schema.String,
        sources: Schema.Array(Schema.Struct({ ...Struct.pick(Rendition.fields, ['width', 'mime']), src: Schema.String })),
        alt: Alt,
        focus: Schema.optionalKey(Rendition.Focus),
    }),
) {}

const Model = Schema.Struct({ attempt: Schema.Int, status: Schema.Literals(['pending', 'loaded', 'failed']) });

const Message = UiSchema.TaggedEnum({ Loaded: {}, FailedLoad: {}, ClickedRetry: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const sourced = ({ image, src, sources }: Still) => {
    const original = { width: image.width, mime: image.mime, src };
    const srcset = (renditions: readonly (typeof original)[]) => Rendition.srcset(renditions, Struct.get('src'));
    const own = Option.liftPredicate(
        Array.filter(sources, ({ mime }) => mime === image.mime),
        Array.isReadonlyArrayNonEmpty,
    ).pipe(Option.map((rungs) => [...rungs, original]));
    const hdr = Option.filter(Option.fromUndefinedOr(image.dynamicRange), MediaAsset.cases.video.fields.dynamicRange.guards.High).pipe(
        Option.andThen(own),
        Option.map((rungs) => ({ media: high, mime: image.mime, srcset: srcset(rungs) })),
    );
    const groups = Rendition.sources(Option.isSome(own) ? [...sources, original] : sources).map(({ mime, renditions }) => ({ media: undefined, mime, srcset: srcset(renditions) }));
    return {
        sources: [...Option.toArray(hdr), ...groups],
        preloads: [
            ...Option.toArray(hdr),
            {
                ...Option.getOrElse(Array.head(groups), () => ({ mime: image.mime, srcset: undefined })),
                media: Option.isSome(hdr) ? `not all and ${high}` : undefined,
            },
        ],
    };
};

const Settle = Mount.make('PictureSettle', {}, (node: HTMLImageElement) =>
    node.complete
        ? Effect.tryPromise({ try: () => node.decode(), catch: () => Message.FailedLoad() }).pipe(Effect.match({ onSuccess: () => Message.Loaded(), onFailure: Function.identity }))
        : Effect.callback<typeof Message.Type>((resume, signal) => {
              node.addEventListener('load', () => resume(Effect.succeed(Message.Loaded())), { once: true, signal });
              node.addEventListener('error', () => resume(Effect.succeed(Message.FailedLoad())), { once: true, signal });
          }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Picture = Object.assign(
    Html.component({
        name: 'MediaPicture',
        props: Schema.Struct({ ...Still.fields, sizes: Schema.NonEmptyString, priority: Priority }),
        model: Model,
        message: Message,
        reads: { locale: { provider: Messages.Locale, optional: true } },
    }).make({
        init: () => ({ attempt: 0, status: 'pending' as const }),
        update: {
            Loaded: ($) => $.evolve({ status: 'loaded' }),
            FailedLoad: ($) => $.evolve({ status: 'failed' }),
            ClickedRetry: ($) => $.evolve({ attempt: (attempt) => attempt + 1, status: 'pending' }),
        },
        head: ({ props: { sizes, priority, ...still } }) =>
            loads[priority].preload
                ? sourced(still).preloads.map(({ media, mime, srcset }) => {
                      const attributes: HtmlHead.LinkAttributes & { readonly fetchpriority: 'high' } = { rel: 'preload', as: 'image', href: still.src, type: mime, media, imagesrcset: srcset, imagesizes: srcset === undefined ? undefined : sizes, fetchpriority: 'high' };
                      return HtmlHead.link({ ...attributes, key: `${mime} ${media ?? 'all'} ${still.src}` });
                  })
                : [],
        view: (h, { attempt, status }) => {
            const { image, src, alt, focus, sizes, priority } = h.props;
            const { lazy, fetchpriority, decoding } = loads[priority];
            const text = messages(h.reads.locale ?? undetermined);
            const pending = status === 'pending';
            const sized = lazy ? `auto, ${sizes}` : sizes;
            return status === 'failed'
                ? h.div
                      .attrs({ role: 'status', 'data-media-picture': '', 'data-status': status })
                      .style({ aspectRatio: `${image.width} / ${image.height}` })
                      .children(h.p(text.failed), h.button.attr('type', 'button').on('click', Message.ClickedRetry()).children(text.retry), h.a.attrs({ href: src, rel: 'noreferrer', target: '_blank' }).children(text.original))
                : h.picture
                      .key(`${attempt}`)
                      .attrs({ 'data-media-picture': '', 'data-status': status })
                      .children(
                          ...sourced(h.props).sources.map(({ media, mime, srcset }) => h.source.attrs({ media, type: mime, srcset, sizes: sized })),
                          h.img
                              .attrs({
                                  src,
                                  alt: Alt.match(alt, { Decorative: () => '', Described: ({ text: described }) => described }),
                                  width: `${image.width}`,
                                  height: `${image.height}`,
                                  loading: lazy ? 'lazy' : undefined,
                                  fetchpriority,
                                  decoding,
                              })
                              .style({
                                  '--media-focus': focus === undefined ? undefined : `${focus.x * 100}% ${focus.y * 100}%`,
                                  '--media-color': pending ? image.color : undefined,
                                  '--media-placeholder': pending && image.placeholder !== undefined ? `url("${image.placeholder.dataUrl()}")` : undefined,
                              })
                              .onMount(Settle()),
                      );
        },
    }),
    { Alt, Priority, Still },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Picture };
