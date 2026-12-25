import { formatForAria } from '@tanstack/hotkeys';
import { Array, type Effect, Option, Predicate, Schema, SchemaGetter, Struct } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import type { Component, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { type ButtonElement, Menu, Menubar, MenuEvents, MenuProps } from 'effect/ui/kit';
import { ActionButton } from '#/actions/button';
import { decorate, type StyleOptions } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { DisplayShortcut } from '#/display/shortcut';
import { LocaleProvider } from '#/localization';
import { popup } from '#/popup';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry<Msg, R> = (ActionButton<Msg, R> & { readonly part?: undefined }) | ActionMenu<Msg, R>;

interface ActionMenu<Msg, R = never> extends ListItem<Msg, R> {
    readonly id?: string | undefined;
    readonly tone?: StyleOptions['tone'];
    readonly group?: string | undefined;
    readonly collapse?: 'label' | 'icon' | 'menu' | undefined;
    readonly message?: Msg | undefined;
    readonly href?: string | undefined;
    readonly actions: readonly (Entry<Msg, R> | null)[];
}

interface PlacementOptions<Msg, R> extends StyleOptions {
    readonly key?: string | undefined;
    readonly heading?: View.Input<Msg, R>;
    readonly filter?: string | undefined;
    readonly side?: (typeof MenuProps)['Type']['side'];
    readonly align?: (typeof MenuProps)['Type']['align'];
    readonly radius?: number | undefined;
}

interface TriggerOptions<Msg, R> extends PlacementOptions<Msg, R> {
    readonly trigger?: ButtonElement<Msg, R> | undefined;
    readonly openOn?: 'press' | 'context-menu' | undefined;
    readonly over?: View.Input<Msg, R>;
}

interface MenubarOptions<Msg, R> extends StyleOptions {
    readonly key?: string | undefined;
    readonly label: string;
    readonly menus: readonly ActionMenu<Msg, R>[];
}

const MenuOptions = MenuProps.mapFields(Struct.assign(popup.fields));

const EffectsById = Schema.declare((value): value is ReadonlyMap<string, Effect.Effect<unknown, string>> => value instanceof Map).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'an action comes from the view that draws it'), encode: SchemaGetter.succeed(null) }));

// --- [STATE] ---------------------------------------------------------------------------

const MenuPopup = popup(Menu, MenuOptions);

const ActionMenuState = decorate(
    Html.component({ name: 'Menu', props: Schema.Struct({ menu: MenuOptions, effects: EffectsById, searchable: Schema.Boolean }), model: Schema.Struct({ query: Schema.String }), message: MenuEvents, events: MenuEvents, reads: { locale: { provider: LocaleProvider, optional: true } }, restore: false }).make({
        init: () => ({ query: '' }),
        update: {
            RequestedOpen: ($, event) => $.emit(event),
            RequestedClose: ($, event) => $.emit(event),
            Highlighted: ($, event) => $.emit(event),
            RequestedQuery: ($, { query }) => $.set({ query }),
            Settled: ($, event) => $.set({ query: event.open ? $.model.query : '' }).emit(event),
            Picked: ($, event) => Option.match(Option.fromNullishOr($.props.effects.get(event.value)), { onNone: () => $.emit(event), onSome: (run) => $.run(ActionButton.start(event.value, run, $.reads.locale)) }),
        },
        parts: (p, { query }) => p.child(MenuPopup, { props: { ...p.props.menu, ...(p.props.searchable && { query, autoHighlight: true }) }, onEmit: (event) => event, parts: (parts) => ({ ...parts, words: LocaleProvider.text(p.reads.locale) }) }),
    }),
);

type Parts = Component.Headless.Parts<typeof ActionMenuState>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const getId = ({ id, label }: { readonly id?: string | undefined; readonly label: string }) => id ?? label;

const isMenu = <Msg, R>(entry: Entry<Msg, R>): entry is ActionMenu<Msg, R> => 'actions' in entry;

const isDisabled = ({ disabled = false }: { readonly disabled?: boolean | string | undefined }) => disabled !== false;

const getChoice = <Msg, R>({ group }: Entry<Msg, R>) => (Predicate.isObject(group) ? group : undefined);

const getGroupLabel = <Msg, R>(entry: Entry<Msg, R>) => getChoice(entry)?.label ?? (Predicate.isString(entry.group) ? entry.group : '');

const toMenuItem = <Msg, R>(entry: Entry<Msg, R>) => ({ value: getId(entry), label: entry.label, disabled: isDisabled(entry), checked: isMenu(entry) ? undefined : entry.checked });

const toEffectEntry = <Msg, R>(entry: Entry<Msg, R>) => (isMenu(entry) || entry.effect === undefined || entry.hold !== undefined ? [] : [[getId(entry), entry.effect] as const]);

const getMessage = <Msg, R>(entry: Entry<Msg, R>) => (isMenu(entry) ? entry.message : (entry.hold?.instead ?? entry.message));

const listEntries = <Msg, R>({ actions, message, href, ...self }: ActionMenu<Msg, R>): readonly (Entry<Msg, R> | null)[] => {
    const ownAction = href === undefined ? { ...self, message } : { ...self, href };
    return message === undefined && href === undefined ? actions : [ownAction, ...actions];
};

const drawSubmenu = <Msg, R>(h: Html.H<Msg>, parts: Parts, menu: ActionMenu<Msg, R>) => {
    const value = getId(menu);
    const trailing = h.span.attrs({ part: 'submenuIndicator', 'aria-hidden': 'true' });
    return drawMenu(h, menu, {}, value, (submenu) => ListItem(h, { ...menu, trailing }, decorate(parts.item({ element: submenu.submenuTrigger(h.div), value }), 'item', { tone: menu.tone })));
};

const drawAction = <Msg, R>(h: Html.H<Msg>, parts: Parts, entry: Exclude<Entry<Msg, R>, ActionMenu<Msg, R>>) => {
    const { checked, shortcut, href, effect, result, tone, leading, trailing } = entry;
    const value = getId(entry);
    const target = { element: h.div, value };
    const indicator = checked === undefined ? undefined : h.span.attrs({ part: 'menuIndicator', 'data-control': getChoice(entry) === undefined ? 'check' : 'radio', 'data-checked': checked ? '' : undefined, 'aria-hidden': 'true' });
    const shortcutLabel = shortcut === undefined ? undefined : DisplayShortcut(h, { keys: shortcut }).attr('aria-hidden', 'true');
    const item = { ...entry, leading: leading ?? indicator, trailing: trailing ?? shortcutLabel ?? (leading === undefined ? undefined : indicator) };
    const attributes = { 'aria-keyshortcuts': shortcut === undefined ? undefined : formatForAria(shortcut), 'aria-busy': result?.waiting === true ? 'true' : undefined } as const;
    const outcomes = [effect === undefined ? undefined : ActionButton.Response(h, { key: value, props: { id: value, interactive: false }, onEmit: () => undefined }), result === undefined ? undefined : ActionButton.Outcome(h, { key: value, props: { result } })];
    const drawChoice = () => (getChoice(entry) === undefined ? parts.checkboxItem(target) : parts.radioItem({ ...target, closeOnClick: true }));
    return href === undefined
        ? ListItem(h, item, decorate(checked === undefined ? parts.item({ ...target, closeOnClick: effect === undefined }) : drawChoice(), 'item', { tone }))
              .attrs(attributes)
              .children(outcomes)
        : ListItem(h, item, decorate(parts.linkItem({ element: h.a.attr('href', isDisabled(entry) ? undefined : href), value, closeOnClick: true }), 'item', { tone }))
              .attrs(attributes)
              .children(outcomes);
};

const drawEntry = <Msg, R>(h: Html.H<Msg>, parts: Parts, entry: Entry<Msg, R>): View.Content<Msg, R | AtomRegistry.AtomRegistry> => (isMenu(entry) ? drawSubmenu(h, parts, entry) : drawAction(h, parts, entry));

const drawSection = <Msg, R>(h: Html.H<Msg>, parts: Parts, section: Array.NonEmptyReadonlyArray<Entry<Msg, R>>) => {
    const label = getGroupLabel(section[0]);
    const rows = section.map((entry) => drawEntry(h, parts, entry));
    const drawGroup = () => (label === '' ? rows : parts.group({ element: h.div, group: label }).children(parts.groupLabel({ element: decorate(h.div, 'description'), group: label }).children(label), rows));
    return getChoice(section[0]) === undefined ? drawGroup() : parts.radioGroup(h.div).attr('aria-label', label).children(rows);
};

const drawMenu = <Msg, R>(h: Html.H<Msg>, menu: ActionMenu<Msg, R>, { key = getId(menu), heading, filter, side, align, size, density, scheme, radius }: PlacementOptions<Msg, R>, parentItem: string | undefined, drawTrigger: (parts: Parts) => View.Input<Msg, R>): View.Child<Msg, R | AtomRegistry.AtomRegistry> => {
    const slots = listEntries(menu);
    const entries = slots.filter(Predicate.isNotNull);
    const placement = radius === undefined ? { side, align } : ({ side: 'bottom', align: 'center', sideOffset: radius * -1.5, collisionAvoidance: { side: 'shift', align: 'shift' }, positionMethod: 'fixed' } as const);
    const sections = Array.match(entries, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => getGroupLabel(left) === getGroupLabel(right)) });
    return ActionMenuState(h, {
        key,
        props: { menu: { items: entries.map(toMenuItem), disabled: isDisabled(menu) || entries.every(({ disabled }) => disabled === true), ...placement, parentItem }, effects: new Map(entries.flatMap(toEffectEntry)), searchable: filter !== undefined },
        onEmit: {
            Picked: ({ value }) =>
                Array.findFirst(entries, (entry) => getId(entry) === value).pipe(
                    Option.map(getMessage),
                    Option.getOrUndefined,
                ),
            RequestedOpen: () => undefined,
            RequestedClose: () => undefined,
            RequestedQuery: () => undefined,
            Highlighted: () => undefined,
            Settled: () => undefined,
        },
        view: (parts) => {
            const drawRing = () => slots.map((entry, index) =>
                    h.div
                        .key(`slot-${index}`)
                        .attr('part', 'radialSlot')
                        .style({ '--slot-index': `${index}`, '--slot-count': `${slots.length}` })
                        .children(entry === null ? undefined : drawEntry(h, parts, entry)),
                );
            const drawList = () =>
                sections.flatMap((section, index) => [
                    index === 0 ? undefined : parts.separator(decorate(h.div, 'separator')).key(`separator-${index}`),
                    h.div
                        .key(`section-${index}`)
                        .attr('part', 'Menu-section')
                        .children(drawSection(h, parts, section)),
                ]);
            const rows = radius === undefined ? drawList() : drawRing();
            const header = [
                heading === undefined ? undefined : h.div.attr('part', 'menuHeading').children(heading),
                filter === undefined ? undefined : parts.input(h.input.attrs({ 'aria-label': filter, placeholder: filter, form: '' })),
            ];
            const hasNoHeader = heading === undefined && filter === undefined;
            const attributes = { 'aria-label': menu.label, 'data-size': size, 'data-density': density, 'data-scheme': scheme, 'data-radial': radius === undefined ? undefined : '', style: radius === undefined ? undefined : `--radius: ${radius}px` };
            return h.span.attr('part', 'Menu-root').children(drawTrigger(parts), parts.mounted ? parts.positioner(h.div).children(parts.popup(h.div.attrs(attributes)).children(hasNoHeader ? rows : [...header, parts.list(h.div).children(rows), parts.empty(h.div)?.children(parts.words.noResults)])) : undefined);
        },
    });
};

const drawMenubar = <Msg, R>(h: Html.H<Msg>, { key, label, menus, ...styles }: MenubarOptions<Msg, R>) =>
    Menubar(h, {
        key: key ?? label,
        view: (bar) =>
            bar
                .root(h.div.attrs({ part: 'Menubar-root', 'aria-label': label }))
                .children(menus.map((menu) => drawMenu(h, menu, styles, undefined, (parts) => ActionButton(h, { ...styles, variant: 'ghost', label: menu.label, leading: menu.leading, disabled: menu.disabled, element: parts.trigger({ element: h.button }) })))),
    });

const drawTriggered = <Msg, R>(h: Html.H<Msg>, options: ActionMenu<Msg, R> & TriggerOptions<Msg, R>) => {
    const { label, leading, disabled, density, variant, size, tone, openOn = 'press', over } = options;
    const isEmpty = listEntries(options).filter(Predicate.isNotNull).every(({ disabled: reason }) => reason === true);
    const button = options.trigger ?? ActionButton(h, { label, leading, disabled: disabled ?? isEmpty, density, variant, size, tone });
    const hasTrigger = openOn === 'press' && (options.trigger !== undefined || over === undefined);
    const contextArea = openOn === 'press' ? over : (over ?? button);
    return drawMenu(h, options, options, undefined, (parts) => [hasTrigger ? parts.trigger({ element: button }) : undefined, contextArea === undefined ? undefined : parts.contextTrigger(h.div.attr('part', 'Menu-area')).children(contextArea)]);
};

const ActionMenu = <Msg, R = never>(h: Html.H<Msg>, options: (ActionMenu<Msg, R> & TriggerOptions<Msg, R> & { readonly menus?: undefined }) | (MenubarOptions<Msg, R> & { readonly actions?: undefined })): View.Child<Msg, R | AtomRegistry.AtomRegistry> => (options.menus === undefined ? drawTriggered(h, options) : drawMenubar(h, options));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionMenu };
