import { translate } from '@rasm/intl/translate';
import { Icon } from '@rasm/web-ui/display/icon';
import { Equal, Function, Schema, Stream, UndefinedOr } from 'effect';
import { Subscription, UiSchema } from 'effect/ui';
import { type Html, HtmlMount } from 'effect/ui/html';
import { FileX } from 'lucide';
import type { MediaAsset } from '#/asset';

// --- [TYPES] ---------------------------------------------------------------------------

class LoadState extends Schema.Opaque<LoadState>()(Schema.Struct({ attempt: Schema.Int, status: Schema.Literals(['loading', 'loaded', 'error']) })) {
    static readonly Failure = Schema.Literals(['details', 'icon']);
    static readonly cases = { Loaded: {}, FailedLoad: {}, Reloaded: {} };
    static readonly Message = UiSchema.TaggedEnum(LoadState.cases);
    static readonly initial: LoadState = { attempt: 0, status: 'loading' };

    static readonly next = ({ attempt, status }: LoadState, message: typeof LoadState.Message.Type, { retained = false }: { readonly retained?: boolean } = {}): LoadState =>
        LoadState.Message.match(message, { Loaded: () => ({ attempt, status: 'loaded' as const }), FailedLoad: () => ({ attempt, status: 'error' as const }), Reloaded: () => (retained && status === 'loaded' ? { attempt, status } : { attempt: attempt + 1, status: 'loading' as const }) });

    static readonly reload =
        <Props>(source: (props: Props) => unknown) =>
        (props: Props, previous: Props) =>
            Equal.equals(source(props), source(previous)) ? undefined : LoadState.Message.Reloaded();

    static readonly failed = (node: HTMLMediaElement) => Stream.fromEventListener(node, 'error', { capture: true }).pipe(Stream.take(1), Stream.as(LoadState.Message.FailedLoad()));
    static readonly firstReveal = (node: HTMLElement, visibility = HtmlMount.onScreen(node, {})) => visibility.pipe(Stream.filter(Function.identity), Stream.take(1));
    static readonly reconnected = ({ status }: LoadState) => status === 'error' && Subscription.make('MediaReconnected', Stream.suspend(() => Stream.fromEventListener(globalThis.window, 'online')).pipe(Stream.as(LoadState.Message.Reloaded())));

    static readonly failure = <Msg>(
        h: Html.H<Msg | typeof LoadState.Message.Type>,
        {
            kind,
            name,
            href,
            form = 'details',
            extent,
            locale,
        }: {
            readonly kind: (typeof MediaAsset.Type)['kind'];
            readonly name?: string | undefined;
            readonly href: string | undefined;
            readonly form?: typeof LoadState.Failure.Type | undefined;
            readonly extent?: Pick<typeof MediaAsset.cases.image.Type, 'width' | 'height'> | undefined;
            readonly locale: Intl.Locale | undefined;
        },
    ) => {
        const text = localization(locale);
        const box = h.div.attrs({ class: 'part-failure part-LoadState-failure', 'data-kind': kind }).style({ aspectRatio: extent === undefined ? undefined : `${extent.width} / ${extent.height}` });
        return form === 'icon'
            ? box.attrs({ role: 'img', 'aria-label': name ?? text[kind], title: text[kind] }).children(Icon(h, FileX))
            : box.attr('role', 'status').children(
                  UndefinedOr.map(name, (subject) => h.p.attrs({ dir: 'auto', class: 'part-name part-LoadState-name' }).children(subject)),
                  h.p(text[kind]),
                  h.button.attr('type', 'button').on('click', LoadState.Message.Reloaded()).children(text.retry),
                  UndefinedOr.map(href, (address) => h.a.attrs({ href: address, rel: 'noreferrer', target: '_blank' }).children(text.original)),
              );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const localization = translate(
    'en',
    { image: 'Image failed to load', video: 'Video failed to play', audio: 'Audio failed to play', model: 'Model failed to load', retry: 'Try again', original: 'Open original file' },
    {
        fa: { image: 'بارگذاری تصویر انجام نشد', video: 'پخش ویدیو انجام نشد', audio: 'پخش صدا انجام نشد', model: 'بارگذاری مدل انجام نشد', retry: 'تلاش دوباره', original: 'باز کردن فایل اصلی' },
        ar: { image: 'تعذّر تحميل الصورة', video: 'تعذّر تشغيل الفيديو', audio: 'تعذّر تشغيل الصوت', model: 'تعذّر تحميل النموذج', retry: 'إعادة المحاولة', original: 'فتح الملف الأصلي' },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { LoadState };
