import { Array, Predicate, Schema } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import type { View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { type ButtonElement, Toolbar, ToolbarProps } from 'effect/ui/kit';
import { ActionButton } from '#/actions/button';
import { ActionMenu } from '#/actions/menu';
import { decorate, type StyleOptions } from '#/decorate';
import { LocaleProvider } from '#/localization';
import { Overflow } from '#/overflow';

// --- [TYPES] ---------------------------------------------------------------------------

type Tool<Msg, R> = ActionButton<Msg, R> | ActionMenu<Msg, R> | ((button: ButtonElement<Msg, R>) => View.Content<Msg, R>);

type Field<Msg, R> = Html.VoidElement<Msg, R, Html.EventsOf<'input'>, HTMLInputElement, 'input'>;

interface Options<Msg, R> extends StyleOptions {
    readonly key?: string | undefined;
    readonly label: string;
    readonly axis?: 'inline' | 'block' | undefined;
    readonly actions: readonly Tool<Msg, R>[];
    readonly trailing?: View.Input<Msg, R> | ((field: Field<Msg, R>) => View.Input<Msg, R>);
    readonly grows?: number | undefined;
}

const Layout = Schema.Literals(['full', 'collapsed']);

// --- [VALUES] --------------------------------------------------------------------------

const fieldValue = 'field';

const menuValue = 'menu';

// --- [STATE] ---------------------------------------------------------------------------

const isCollapsed = Schema.is(Layout.pick(['collapsed']));

const ToolbarState = decorate(
    Html.component({
        name: 'Toolbar',
        props: Schema.Struct({ toolbar: ToolbarProps, menuValues: Schema.Array(Schema.String), collapsible: Schema.Boolean }),
        model: Schema.Struct({ layout: Layout }),
        message: Overflow.Message,
        reads: { locale: { provider: LocaleProvider, optional: true } },
        restore: false,
    }).make({
        init: () => ({ layout: 'full' }),
        update: { Arranged: ($, { layout }) => $.set({ layout: isCollapsed(layout) ? layout : 'full' }), Fitted: ($) => $.model },
        parts: (p, { layout }) => {
            const { toolbar, menuValues, collapsible } = p.props;
            const hiddenValues = isCollapsed(layout) ? menuValues : [menuValue];
            return p.child(Toolbar, {
                props: { ...toolbar, items: toolbar.items.map((item) => (hiddenValues.includes(item.value) ? { ...item, disabled: true, focusableWhenDisabled: false } : item)) },
                parts: (parts) => ({ ...parts, words: LocaleProvider.text(p.reads.locale), root: p.part(parts.root, (b) => (collapsible ? b.onMount(Overflow({ layouts: Layout.literals })) : b)) }),
            });
        },
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const getGroupLabel = <Msg, R>(tool: Tool<Msg, R>) => {
    const group = Predicate.isFunction(tool) ? '' : (tool.group ?? '');
    return Predicate.isString(group) ? group : group.label;
};

const isMenu = <Msg, R>(tool: ActionButton<Msg, R> | ActionMenu<Msg, R>): tool is ActionMenu<Msg, R> => 'actions' in tool;

const listMenuAction = <Msg, R>(tool: Tool<Msg, R>): ActionMenu<Msg, R>['actions'] => (Predicate.isFunction(tool) || tool.collapse !== 'menu' || (!isMenu(tool) && tool.part !== undefined) ? [] : [isMenu(tool) ? tool : { ...tool, part: undefined }]);

const drawAction = <Msg, R>(h: Html.H<Msg>, tool: ActionButton<Msg, R> | ActionMenu<Msg, R>, styles: StyleOptions, button: ButtonElement<Msg, R>, link: () => Html.Element<Msg, R, Html.EventsOf<'a'>, HTMLAnchorElement, 'a'>): View.Content<Msg, R | AtomRegistry.AtomRegistry> => {
    const defaults = { variant: 'ghost', ...styles } as const;
    const drawButton = (action: ActionButton<Msg, R>) => (action.href === undefined ? ActionButton(h, { ...defaults, ...action, element: button }) : ActionButton(h, { ...defaults, ...action, element: link().attr('data-collapse', action.collapse) }));
    return isMenu(tool) ? ActionMenu(h, { ...styles, ...tool, trigger: ActionButton(h, { ...defaults, label: tool.label, leading: tool.leading, disabled: tool.disabled, element: button }) }) : drawButton(tool);
};

const ActionToolbar = <Msg, R = never>(h: Html.H<Msg>, { key, label, axis = 'inline', actions, trailing, grows, ...styles }: Options<Msg, R>): View.Child<Msg, R | AtomRegistry.AtomRegistry> => {
    const tools = actions.map((tool, index) => ({ tool, collapse: Predicate.isFunction(tool) ? undefined : tool.collapse, value: Predicate.isFunction(tool) ? `${index}` : (tool.id ?? tool.label), menuActions: listMenuAction(tool) }));
    const sections = Array.match(tools, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => getGroupLabel(left.tool) === getGroupLabel(right.tool)) });
    const menuTools = tools.filter(({ menuActions }) => menuActions.length > 0);
    const extraValues = [...(menuTools.length === 0 ? [] : [menuValue]), ...(Predicate.isFunction(trailing) ? [fieldValue] : [])];
    return ToolbarState(h, {
        key: key ?? label,
        props: {
            collapsible: tools.some(({ collapse }) => collapse !== undefined),
            menuValues: menuTools.map(({ value }) => value),
            toolbar: { items: [...tools.map(({ value }) => value), ...extraValues].map((value) => ({ value })), groups: sections.map(([{ tool }]) => ({ value: getGroupLabel(tool) })).filter(({ value }) => value !== ''), orientation: axis === 'block' ? 'vertical' : 'horizontal' },
        },
        view: (toolbar) => {
            const drawTool = ({ tool, value, collapse, menuActions }: (typeof tools)[number]) => {
                const button = toolbar.button({ element: h.button.key(value).attr('data-collapse', collapse === 'menu' && menuActions.length === 0 ? undefined : collapse), value });
                return Predicate.isFunction(tool) ? tool(button) : drawAction(h, tool, styles, button, () => toolbar.link({ element: h.a.key(value), value }));
            };
            const content = sections.flatMap((section, index) => {
                const name = getGroupLabel(section[0].tool);
                const buttons = section.map(drawTool);
                return [
                    index === 0 ? undefined : toolbar.separator(decorate(h.div, 'separator')).key(`separator-${index}`),
                    ...(name === ''
                        ? buttons
                        : [
                              toolbar
                                  .group({ element: h.div.key(`group-${name}`), value: name })
                                  .attrs({ role: 'group', 'aria-label': name })
                                  .children(buttons),
                          ]),
                ];
            });
            const drawMenu = () =>
                ActionMenu(h, {
                    ...styles,
                    key: menuValue,
                    label: toolbar.words.actions,
                    actions: menuTools.flatMap(({ menuActions }) => menuActions),
                    trigger: ActionButton(h, {
                        variant: 'ghost',
                        ...styles,
                        shape: 'square',
                        label: toolbar.words.actions,
                        leading: h.span.attrs({ part: 'menuEllipsis', 'aria-hidden': 'true' }),
                        element: toolbar.button({ element: h.button.key(menuValue).attr('data-collapse-menu', ''), value: menuValue }),
                    }),
                });
            return toolbar
                .root(h.div.attrs({ 'aria-label': label, 'data-grows': grows === undefined ? undefined : '', style: grows === undefined ? undefined : `--grows: ${grows}` }))
                .children(content, menuTools.length === 0 ? undefined : drawMenu(), Predicate.isFunction(trailing) ? trailing(toolbar.input({ element: h.input, value: fieldValue })) : trailing);
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionToolbar };
