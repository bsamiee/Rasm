import { Format } from '@rasm/intl/format';
import { Cause, Effect, Predicate, Schema, Stream } from 'effect';
import { Subscription, View } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';
import { LocaleProvider } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ badge: Schema.Union([Schema.Literals(['none', 'attention']), Schema.Int]), mark: Schema.String, colors: Schema.Struct({ light: Schema.String, dark: Schema.String }), limit: Schema.optionalKey(Schema.Int) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatBadge = ({ badge, limit = 99 }: typeof Props.Type, locale = new Intl.Locale('en')): string | undefined => {
    const format = Format.of(locale);
    const count = Predicate.isNumber(badge) ? `${format.number(Math.min(badge, limit))}${badge > limit ? '+' : ''}` : '';
    return badge === 'none' || badge === 0 ? undefined : count;
};

const renderIcon = ({ mark, colors }: typeof Props.Type, label: string | undefined): string => {
    const width = Math.min(16, 5 + 4 * (label?.length ?? 0));
    const pill = (margin: number, fill: string) => `<rect x="${16 - width - margin}" y="${-margin}" width="${width + 2 * margin}" height="${9 + 2 * margin}" rx="${4.5 + margin}" fill="${fill}"/>`;
    const mask = (id: string, cut: string) => `<mask id="${id}"><rect width="16" height="16" fill="#fff"/>${cut}</mask>`;
    const badge = label === undefined ? '' : `${mask('ring', pill(1, '#000'))}${mask('text', `<text x="${16 - width / 2}" y="7.2" text-anchor="middle">${label}</text>`)}<g mask="url(#text)">${pill(0, 'currentColor')}</g>`;
    return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><style>svg{color:${colors.light}}text{font:700 7.5px ui-sans-serif,system-ui}@media(prefers-color-scheme:dark){svg{color:${colors.dark}}}</style><g${label === undefined ? '' : ' mask="url(#ring)"'}>${mark}</g>${badge}</svg>`;
};

const setAppBadge = (badge: (typeof Props.Type)['badge']) => {
    const count = Predicate.isNumber(badge) ? badge : { attention: undefined, none: 0 }[badge];
    return 'setAppBadge' in navigator ? Effect.ignore(Effect.tryPromise({ try: () => navigator.setAppBadge(count), catch: (cause) => new Cause.UnknownError(cause) })) : Effect.void;
};

const Badge = Html.component({ name: 'PageBadge', props: Props, model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    head: ({ props, reads }): readonly HtmlHead.Link[] => [HtmlHead.link({ rel: 'icon', type: 'image/svg+xml', sizes: 'any', href: `data:image/svg+xml,${encodeURIComponent(renderIcon(props, formatBadge(props, reads.locale)))}`, key: 'PageBadge' })],
    subscriptions: ({ props: { badge } }) => [Subscription.make('badge', [badge], () => Stream.fromEffectDrain(Effect.andThen(setAppBadge(badge), Effect.never))), Subscription.make('end', [], () => Stream.fromEffectDrain(Effect.onExit(Effect.never, () => setAppBadge('none'))))],
    view: () => View.text(''),
});

const PageBadge = <Msg>(h: Html.H<Msg>, options: typeof Props.Type) => Badge(h, { key: 'PageBadge', props: options });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PageBadge };
