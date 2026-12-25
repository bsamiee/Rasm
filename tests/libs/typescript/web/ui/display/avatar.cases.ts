import { DisplayAvatar } from '@rasm/web-ui/display/avatar';
import { Badge } from '@rasm/web-ui/display/badge';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const people = [{ name: 'Eli Wren', src: 'data:image/svg+xml,<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"><rect width="1" height="1" fill="rgb(0,0,255)"/></svg>', presence: 'online' }, { name: 'علی رضایی', src: '/no-such-picture.png' }, { name: 'Noor' }] as const;

const Faces = Html.component({ name: 'Faces', props: Schema.Struct({ topmost: Schema.Literals(['first', 'last']) }), model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div.children(
            DisplayAvatar(h, { label: 'Members', people, total: 151, topmost: h.props.topmost, size: 'l' }),
            h.p.children(DisplayAvatar(h, { name: 'Eli Wren', presence: 'busy' }), 'Eli Wren'),
            h.p.children(DisplayAvatar(h, { name: 'Acme', shape: 'entity', decorative: false })),
            h.p.children('Tasks ', Badge(h, { count: 1204, formatLabel: (count) => `${count} tasks` }), Badge(h, { count: 7, formatLabel: (count) => `${count} notes`, tone: 'danger' })),
        ),
});

const Page = Html.component({ name: 'Page', props: Schema.Struct({ locale: Schema.String, topmost: Schema.Literals(['first', 'last']) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale(h.props.locale) }, view: (region) => h.div.attrs(region).children(Faces(h, { props: { topmost: h.props.topmost } })) }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const AvatarCases = Case.make(Page, { english: { props: { locale: 'en', topmost: 'first' } }, persian: { props: { locale: 'fa', topmost: 'last' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvatarCases };
