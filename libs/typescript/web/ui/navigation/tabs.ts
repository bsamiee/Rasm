import { ScrollReveal } from '@rasm/web-interaction/scroll/reveal';
import { Array, Schema } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Tabs } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { ListItem } from '#/display/list-item';

// --- [TYPES] ---------------------------------------------------------------------------

const Tab = Schema.Struct({ value: Schema.String, disabled: Schema.Boolean });

const Message = UiSchema.TaggedEnum({ Selected: { value: Schema.String }, ChangedTabs: { previous: Schema.Array(Tab) } });

const Events = UiSchema.TaggedEnum({ ChangedCurrent: { value: Schema.String } });

interface NavigationTab<Msg, R = never> extends ListItem<Msg, R> {
    readonly id: string;
    readonly children: () => View.Input<Msg, R>;
}

interface NavigationTabs<Msg, R = never> extends StyleOptions {
    readonly key?: string | undefined;
    readonly label: string;
    readonly tabs: Array.NonEmptyReadonlyArray<NavigationTab<Msg, R>>;
    readonly current?: string | undefined;
    readonly onCurrent?: ((id: string) => Msg) | undefined;
    readonly presentation?: 'tray' | 'line' | undefined;
    readonly height?: 'current' | 'longest' | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isEnabled = ({ disabled }: typeof Tab.Type): boolean => !disabled;

const hasTab = (tabs: readonly (typeof Tab.Type)[], id: string | undefined): boolean => tabs.some(({ value }) => value === id);

const findNeighbor = (previous: readonly (typeof Tab.Type)[], tabs: readonly (typeof Tab.Type)[], removedId: string): string | undefined => {
    const [before, after] = Array.span(previous, ({ value }) => value !== removedId);
    return [...after, ...Array.reverse(before)].map(({ value }) => tabs.find((tab) => tab.value === value)).find((tab) => tab !== undefined && isEnabled(tab))?.value ?? tabs.find(isEnabled)?.value;
};

const TabsState = decorate(
    Html.component({ name: 'NavigationTabs', props: Schema.Struct({ tabs: Schema.NonEmptyArray(Tab), current: Schema.optional(Schema.String), keepMounted: Schema.Boolean }), model: Schema.Struct({ current: Schema.String }), message: Message, events: Events }).make({
        init: ({ props: { tabs, current } }) => ({ current: current ?? (tabs.find(isEnabled) ?? tabs[0]).value }),
        onPropsChange: ({ tabs }, previous) => (tabs === previous.tabs ? undefined : Message.ChangedTabs({ previous: previous.tabs })),
        update: {
            Selected: ($, { value }) => $.set({ current: value }).emit(Events.ChangedCurrent({ value })),
            ChangedTabs: ($, { previous }) => {
                const { tabs, current = $.model.current } = $.props;
                const neighbor = hasTab(tabs, current) ? undefined : findNeighbor(previous, tabs, current);
                return neighbor === undefined ? $.model : $.set({ current: neighbor }).emit(Events.ChangedCurrent({ value: neighbor }));
            },
        },
        parts: (p, model) => {
            const { tabs, current, keepMounted } = p.props;
            return p.child(Tabs, { props: { value: hasTab(tabs, current) ? (current ?? null) : model.current, tabs, keepMounted }, onEmit: { Selected: ({ value }) => Message.Selected({ value }) }, parts: (parts) => parts });
        },
    }),
    'Tabs',
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const NavigationTabs = <Msg, R = never>(h: Html.H<Msg>, { key, label, tabs, current, onCurrent, presentation = 'line', height = 'current', size, tone, variant, density, scheme }: NavigationTabs<Msg, R>) =>
    TabsState(h, {
        ...(key !== undefined && { key }),
        props: { tabs: Array.map(tabs, ({ id, disabled }) => ({ value: id, disabled: disabled !== undefined && disabled !== false })), current, keepMounted: height === 'longest' },
        onEmit: { ChangedCurrent: ({ value }) => onCurrent?.(value) },
        view: (parts) =>
            parts.root(decorate(h.div, 'tabs', { size, tone, variant, density, scheme, presentation, height })).children(
                parts
                    .list(h.div.key('list'))
                    .attr('aria-label', label)
                    .onMount(ScrollReveal({ item: '[role="tab"][aria-selected="true"]' }))
                    .children(
                        tabs.map((tab) => ListItem(h, tab, parts.tab({ element: h.button.key(tab.id).attr('type', 'button'), value: tab.id }))),
                        parts.indicator(h.span.key('indicator')),
                    ),
                h.div
                    .key('panels')
                    .attr('part', 'panels')
                    .children(
                        tabs.map((tab) => {
                            const panel = parts.panel({ element: h.div.key(tab.id), value: tab.id });
                            return (height === 'longest' ? panel?.attr('hidden', undefined) : panel)?.children(tab.children());
                        }),
                    ),
            ),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { NavigationTabs };
