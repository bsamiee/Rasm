import { Messages } from '@rasm/web-ui/messages';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import type { MediaAsset } from '#/asset';

// --- [CONSTANTS] -----------------------------------------------------------------------

const messages = Messages.make(
    'en',
    {
        image: 'Image failed to load',
        video: 'Video failed to play',
        audio: 'Audio failed to play',
        model: 'Model failed to load',
        retry: 'Try again',
        original: 'Open original file',
    },
    {
        fa: {
            image: 'بارگذاری تصویر انجام نشد',
            video: 'پخش ویدیو انجام نشد',
            audio: 'پخش صدا انجام نشد',
            model: 'بارگذاری مدل انجام نشد',
            retry: 'تلاش دوباره',
            original: 'باز کردن فایل اصلی',
        },
        ar: {
            image: 'تعذّر تحميل الصورة',
            video: 'تعذّر تشغيل الفيديو',
            audio: 'تعذّر تشغيل الصوت',
            model: 'تعذّر تحميل النموذج',
            retry: 'إعادة المحاولة',
            original: 'فتح الملف الأصلي',
        },
    },
);

// --- [MODELS] --------------------------------------------------------------------------

class Load extends Schema.Opaque<Load>()(Schema.Struct({ attempt: Schema.Int, status: Schema.Literals(['pending', 'loaded', 'failed']) })) {
    static readonly cases = { Loaded: {}, FailedLoad: {}, Reloaded: {} };
    static readonly Message = UiSchema.TaggedEnum(Load.cases);
    static readonly initial: Load = { attempt: 0, status: 'pending' };
    static readonly update = {
        Loaded: <M extends Load>({ model }: { readonly model: M }) => ({ ...model, status: 'loaded' as const }),
        FailedLoad: <M extends Load>({ model }: { readonly model: M }) => ({ ...model, status: 'failed' as const }),
        Reloaded: <M extends Load>({ model }: { readonly model: M }) => ({ ...model, attempt: model.attempt + 1, status: 'pending' as const }),
    };
    static readonly reload =
        <Props>(source: (props: Props) => string) =>
        (props: Props, previous: Props) =>
            source(props) === source(previous) ? undefined : Load.Message.Reloaded();
    static readonly failure = <Msg>(h: Html.H<Msg | typeof Load.Message.Type>, { kind, href, extent, locale }: { readonly kind: (typeof MediaAsset.Type)['kind']; readonly href: string; readonly extent: { readonly width: number; readonly height: number } | undefined; readonly locale: Intl.Locale | undefined }) => {
        const text = messages(locale);
        return h.div
            .attrs({ role: 'status', 'data-media-failure': kind })
            .style({ aspectRatio: extent === undefined ? undefined : `${extent.width} / ${extent.height}` })
            .children(h.p(text[kind]), h.button.attr('type', 'button').on('click', Load.Message.Reloaded()).children(text.retry), h.a.attrs({ href, rel: 'noreferrer', target: '_blank' }).children(text.original));
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Load };
