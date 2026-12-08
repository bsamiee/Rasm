import { Messages } from '@rasm/web-ui/messages';
import type { Html } from 'effect/ui/html';
import type { MediaAsset } from '#/asset';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const Failure = <Msg>(h: Html.H<Msg>, { kind, href, extent, locale, retry }: { readonly kind: (typeof MediaAsset.Type)['kind']; readonly href: string; readonly extent: { readonly width: number; readonly height: number } | undefined; readonly locale: Intl.Locale | undefined; readonly retry: Msg }) => {
    const text = messages(locale ?? undetermined);
    return h.div
        .attrs({ role: 'status', 'data-media-failure': kind })
        .style({ aspectRatio: extent === undefined ? undefined : `${extent.width} / ${extent.height}` })
        .children(h.p(text[kind]), h.button.attr('type', 'button').on('click', retry).children(text.retry), h.a.attrs({ href, rel: 'noreferrer', target: '_blank' }).children(text.original));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Failure };
