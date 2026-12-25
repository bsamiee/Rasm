import { translate } from '@rasm/format/translate';
import { Schema, Stream, UndefinedOr } from 'effect';
import { Subscription, UiSchema } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import type { MediaAsset } from '#/asset';

// --- [VALUES] --------------------------------------------------------------------------

const messages = translate(
    'en',
    { image: 'Image failed to load', video: 'Video failed to play', audio: 'Audio failed to play', model: 'Model failed to load', retry: 'Try again', original: 'Open original file' },
    {
        fa: { image: 'بارگذاری تصویر انجام نشد', video: 'پخش ویدیو انجام نشد', audio: 'پخش صدا انجام نشد', model: 'بارگذاری مدل انجام نشد', retry: 'تلاش دوباره', original: 'باز کردن فایل اصلی' },
        ar: { image: 'تعذّر تحميل الصورة', video: 'تعذّر تشغيل الفيديو', audio: 'تعذّر تشغيل الصوت', model: 'تعذّر تحميل النموذج', retry: 'إعادة المحاولة', original: 'فتح الملف الأصلي' },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

class Load extends Schema.Opaque<Load>()(Schema.Struct({ attempt: Schema.Int, status: Schema.Literals(['pending', 'loaded', 'failed']) })) {
    static readonly cases = { Loaded: {}, FailedLoad: {}, Reloaded: {} };
    static readonly Message = UiSchema.TaggedEnum(Load.cases);
    static readonly initial: Load = { attempt: 0, status: 'pending' };
    static readonly next = ({ attempt, status }: Load, message: typeof Load.Message.Type, { retained = false }: { readonly retained?: boolean } = {}): Load =>
        Load.Message.match(message, { Loaded: () => ({ attempt, status: 'loaded' as const }), FailedLoad: () => ({ attempt, status: 'failed' as const }), Reloaded: () => (retained && status === 'loaded' ? { attempt, status } : { attempt: attempt + 1, status: 'pending' as const }) });
    static readonly reload =
        <Props>(source: (props: Props) => string) =>
        (props: Props, previous: Props) =>
            source(props) === source(previous) ? undefined : Load.Message.Reloaded();
    static readonly reconnected = ({ status }: Load) => status === 'failed' && Subscription.make('MediaReconnected', Stream.suspend(() => Stream.fromEventListener(globalThis.window, 'online')).pipe(Stream.as(Load.Message.Reloaded())));
    static readonly failure = <Msg>(
        h: Html.H<Msg | typeof Load.Message.Type>,
        { kind, name, href, extent, locale }: { readonly kind: (typeof MediaAsset.Type)['kind']; readonly name?: string | undefined; readonly href: string | undefined; readonly extent: { readonly width: number; readonly height: number } | undefined; readonly locale: Intl.Locale | undefined },
    ) => {
        const text = messages(locale);
        return h.div
            .attrs({ role: 'status', 'data-media-failure': kind })
            .style({ aspectRatio: extent === undefined ? undefined : `${extent.width} / ${extent.height}` })
            .children(
                UndefinedOr.map(name, (subject) => h.p.attrs({ dir: 'auto', 'data-media-name': '' }).children(subject)),
                h.p(text[kind]),
                h.button.attr('type', 'button').on('click', Load.Message.Reloaded()).children(text.retry),
                UndefinedOr.map(href, (address) => h.a.attrs({ href: address, rel: 'noreferrer', target: '_blank' }).children(text.original)),
            );
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Load };
