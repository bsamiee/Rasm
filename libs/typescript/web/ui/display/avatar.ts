import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, Function, Hash, Result } from 'effect';
import { decorate, type StyleOptions } from '#/decorate';
import type { Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const english = new Intl.Locale('en');

const arabicScript = /\p{Script=Arabic}/v;

const texts = translate(
    'en',
    { online: 'Online', away: 'Away', busy: 'Busy', offline: 'Offline', formatRemaining: (count: number, format: Format) => `${format.number(count)} more`, remainingCount: (count: number, format: Format) => `+${format.number(count, { notation: 'compact' })}` },
    {
        ar: { online: 'متصل', away: 'بعيد', busy: 'مشغول', offline: 'غير متصل', formatRemaining: (count, format) => `${format.number(count)} آخرون`, remainingCount: (count, format) => `+${format.number(count, { notation: 'compact' })}` },
        fa: { online: 'برخط', away: 'دور از دسترس', busy: 'مشغول', offline: 'برون‌خط', formatRemaining: (count, format) => `${format.number(count)} نفر دیگر`, remainingCount: (count, format) => `+${format.number(count, { notation: 'compact' })}` },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

interface Person {
    readonly name: string;
    readonly src?: string | undefined;
    readonly seed?: string | undefined;
    readonly presence?: 'online' | 'away' | 'busy' | 'offline' | undefined;
    readonly shape?: 'person' | 'entity' | undefined;
}

interface People {
    readonly label: string;
    readonly people: readonly Person[];
    readonly total?: number | undefined;
    readonly topmost?: 'first' | 'last' | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const getSegmenters = Function.memoize((locale: Intl.Locale) => ({ grapheme: new Intl.Segmenter(locale, { granularity: 'grapheme' }), word: new Intl.Segmenter(locale, { granularity: 'word' }) }));

const getInitials = (name: string, locale = english): string => {
    const { grapheme, word } = getSegmenters(locale);
    const letters = Array.filterMap(Array.fromIterable(word.segment(name)), ({ isWordLike, segment }) => {
        const first = isWordLike === true ? grapheme.segment(segment).containing(0)?.segment : undefined;
        return first === undefined ? Result.failVoid : Result.succeed(first);
    });
    return [...letters.slice(0, 1), ...letters.slice(1).slice(-1)].join(arabicScript.test(name) ? '\u{200C}' : '').toLocaleUpperCase(locale);
};

const drawPerson = <Msg>(h: Localized<Msg>, { name, src, seed = name, presence, shape, ...styleOptions }: Person & StyleOptions, tag: 'span' | 'li', decorative: boolean) => {
    const text = texts(h.reads.locale);
    const accessibility = decorative ? ({ 'aria-hidden': 'true' } as const) : ({ role: 'img', 'aria-label': name } as const);
    return decorate(h[tag], 'avatar', { ...styleOptions, shape }).children(
        h.span
            .attrs({ class: 'part-portrait', ...accessibility })
            .style({ '--avatar-hue': `${(Hash.string(seed) >>> 0) % 360}` })
            .children(h.span.attrs({ class: 'part-initials', 'aria-hidden': 'true' }).children(getInitials(name, h.reads.locale)), src === undefined ? undefined : h.span.class('part-picture').style({ backgroundImage: `url("${src.replaceAll(/[\n\f\r"\\]/gv, (character) => encodeURIComponent(character))}")` })),
        presence === undefined ? undefined : h.span.attrs({ class: 'part-presence', 'data-state': presence, role: 'img', 'aria-label': text[presence] }),
    );
};

const drawPeople = <Msg>(h: Localized<Msg>, { label, people, total = people.length, topmost = 'first', ...styleOptions }: People & StyleOptions) => {
    const text = texts(h.reads.locale);
    const hiddenCount = total - people.length;
    return decorate(h.ul, 'avatars', { ...styleOptions, topmost })
        .attrs({ role: 'list', 'aria-label': label })
        .children(
            people.map((person, index) => drawPerson(h, person, 'li', false).key(`${index}`)),
            hiddenCount > 0
                ? decorate(h.li.key('remaining').class('part-remaining'), 'avatar').children(h.span.attrs({ class: 'part-portrait', role: 'img', 'aria-label': text.formatRemaining(hiddenCount) }).children(h.span.attrs({ class: 'part-initials', 'aria-hidden': 'true' }).children(text.remainingCount(hiddenCount))))
                : undefined,
        );
};

function DisplayAvatar<Msg>(h: Localized<Msg>, person: StyleOptions & Person & { readonly decorative?: boolean | undefined }): ReturnType<typeof drawPerson<Msg>>;
function DisplayAvatar<Msg>(h: Localized<Msg>, people: StyleOptions & People): ReturnType<typeof drawPeople<Msg>>;
function DisplayAvatar<Msg>(h: Localized<Msg>, options: StyleOptions & ((Person & { readonly decorative?: boolean | undefined }) | People)) {
    return 'people' in options ? drawPeople(h, options) : (({ decorative = true, ...person }) => drawPerson(h, person, 'span', decorative))(options);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DisplayAvatar };
