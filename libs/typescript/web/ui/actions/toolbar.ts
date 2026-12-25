import { Array, Predicate } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { type ButtonElement, Toolbar } from 'effect/ui/kit';
import { ActionButton } from '#/actions/button';
import { ActionMenu } from '#/actions/menu';
import { decorate, type StyleOptions } from '#/decorate';

// --- [TYPES] ---------------------------------------------------------------------------

type Tool<Msg, R> = ActionButton<Msg, R> | ActionMenu<Msg, R> | ((button: ButtonElement<Msg, R>) => View.Content<Msg, R>);

type Field<Msg, R> = Html.VoidElement<Msg, R, Html.EventsOf<'input'>, HTMLInputElement, 'input'>;

interface Options<Msg, R> extends StyleOptions {
    readonly key?: string | undefined;
    readonly label: string;
    readonly axis?: 'inline' | 'block' | undefined;
    readonly actions: readonly Tool<Msg, R>[];
    readonly trailing?: View.Input<Msg, R> | ((field: Field<Msg, R>) => View.Input<Msg, R>);
}

// --- [VALUES] --------------------------------------------------------------------------

const ToolbarParts = decorate(Toolbar);

const fieldValue = 'fieldValue';

// --- [OPERATIONS] ----------------------------------------------------------------------

const getGroupLabel = <Msg, R>(tool: Tool<Msg, R>) => {
    const group = Predicate.isFunction(tool) ? '' : (tool.group ?? '');
    return Predicate.isString(group) ? group : group.label;
};

const drawAction = <Msg, R>(h: Html.H<Msg>, tool: ActionButton<Msg, R> | ActionMenu<Msg, R>, styles: StyleOptions, button: ButtonElement<Msg, R>, link: () => Html.Element<Msg, R, Html.EventsOf<'a'>, HTMLAnchorElement, 'a'>): View.Content<Msg, R | AtomRegistry.AtomRegistry> => {
    const defaults = { variant: 'ghost', ...styles } as const;
    const drawButton = (action: ActionButton<Msg, R>) => (action.href === undefined ? ActionButton(h, { ...defaults, ...action, element: button }) : ActionButton(h, { ...defaults, ...action, element: link() }));
    return 'actions' in tool ? ActionMenu(h, { ...styles, ...tool, trigger: ActionButton(h, { ...defaults, label: tool.label, leading: tool.leading, disabled: tool.disabled, element: button }) }) : drawButton(tool);
};

const ActionToolbar = <Msg, R = never>(h: Html.H<Msg>, { key, label, axis = 'inline', actions, trailing, ...styles }: Options<Msg, R>): View.Child<Msg, R | AtomRegistry.AtomRegistry> => {
    const tools = actions.map((tool, index) => ({ tool, value: Predicate.isFunction(tool) ? `${index}` : (tool.id ?? tool.label) }));
    const sections = Array.match(tools, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => getGroupLabel(left.tool) === getGroupLabel(right.tool)) });
    const fields = Predicate.isFunction(trailing) ? [{ value: fieldValue }] : [];
    return ToolbarParts(h, {
        key: key ?? label,
        props: { items: [...tools.map(({ value }) => ({ value })), ...fields], groups: sections.map(([{ tool }]) => ({ value: getGroupLabel(tool) })).filter(({ value }) => value !== ''), orientation: axis === 'block' ? 'vertical' : 'horizontal' },
        view: (toolbar) => {
            const draw = ({ tool, value }: (typeof tools)[number]) => {
                const button = toolbar.button({ element: h.button.key(value), value });
                return Predicate.isFunction(tool) ? tool(button) : drawAction(h, tool, styles, button, () => toolbar.link({ element: h.a.key(value), value }));
            };
            const content = sections.flatMap((section, index) => {
                const name = getGroupLabel(section[0].tool);
                const buttons = section.map(draw);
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
            return toolbar.root(h.div.attr('aria-label', label)).children(content, Predicate.isFunction(trailing) ? trailing(toolbar.input({ element: h.input, value: fieldValue })) : trailing);
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionToolbar };
