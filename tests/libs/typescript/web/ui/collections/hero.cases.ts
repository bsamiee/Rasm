import { Collection } from '@rasm/web-ui/collection';
import { CollectionHero } from '@rasm/web-ui/collections/hero';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Tab = Schema.Struct({ id: Schema.String, title: Schema.String, split: Schema.optionalKey(Schema.Int) });

const Tabs = Collection.of(Tab, { key: 'id', title: 'title' });

const Message = UiSchema.TaggedEnum({ Opened: { title: Schema.String }, ChangedCurrent: { id: Schema.String } });

const Props = Schema.Struct({ count: Schema.Int, current: Schema.optional(Schema.String), align: Schema.optional(Schema.Literals(['nearest', 'center'])), axis: Schema.optional(Schema.Literals(['inline', 'block'])) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const TabStrip = Html.component({ name: 'TabStrip', props: Props, model: Schema.Struct({ opened: Schema.String, current: Schema.UndefinedOr(Schema.String) }), message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: ({ props: { current } }) => ({ opened: '', current }),
    update: { Opened: ($, { title }) => $.evolve({ opened: title }), ChangedCurrent: ($, { id }) => $.evolve({ current: id }) },
    view: (h, { opened, current }) => {
        const { count, align, axis } = h.props;
        return h.div
            .style({ blockSize: '100%' })
            .children(
                Tabs(h, {
                    label: 'Tabs',
                    items: Array.makeBy(count, (index) => ({ id: `${index}`, title: `Tab ${index + 1}`, ...((index === 2 || index === 3) && { split: 1 }) })),
                    ...(current !== undefined && { current }),
                    item: ({ title }) => h.div.style({ padding: '8px' }).children(title),
                    onCurrent: (id) => Message.ChangedCurrent({ id }),
                    itemAction: ({ title }) => ({ message: Message.Opened({ title }) }),
                    layout: CollectionHero({ width: axis === 'block' ? 90 : 160, neighborScale: 0.8, gap: 12, align, axis, isPair: (previous, next) => previous.split !== undefined && previous.split === next.split }),
                }),
                h.button
                    .attr('type', 'button')
                    .on('click', Message.ChangedCurrent({ id: `${Number(current ?? 0) + 1}` }))
                    .children('Next tab'),
                h.output.attr('aria-label', 'Opened').children(opened),
            );
    },
});

const TabsPage = Html.component({ name: 'TabsPage', props: Schema.Struct({ ...Props.fields, locale: Schema.optional(Schema.String), width: Schema.optional(Schema.Finite) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { locale = 'en', width = 800, ...props } = h.props;
        return LocaleProvider(h, {
            props: { locale: new Intl.Locale(locale) },
            view: (region) =>
                h.div
                    .attrs(region)
                    .style({ inlineSize: `${width}px` })
                    .children(TabStrip(h, { props })),
        });
    },
});

const HeroCases = Case.make(TabsPage, {
    first: { props: { count: 20, current: '0' } },
    middle: { props: { count: 20, current: '9' } },
    pair: { props: { count: 5, current: '1' } },
    two: { props: { count: 2 } },
    narrow: { props: { count: 20, current: '9', width: 260 } },
    persian: { props: { count: 20, current: '0', locale: 'fa' } },
    centered: { props: { count: 20, current: '0', align: 'center' as const } },
    vertical: { props: { count: 20, current: '9', axis: 'block' as const, width: 200 } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeroCases };
