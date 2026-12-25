import { Array, Predicate } from 'effect';
import { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { decorate } from '#/decorate';

// --- [VALUES] --------------------------------------------------------------------------

const rolesNamedByContent: ReadonlySet<string> = new Set(['a', 'button', 'checkbox', 'link', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'radio', 'summary', 'switch', 'tab', 'treeitem']);

// --- [TYPES] ---------------------------------------------------------------------------

interface ListItem<Msg, R = never> {
    readonly label: string;
    readonly description?: string | undefined;
    readonly leading?: View.Input<Msg, R>;
    readonly trailing?: View.Input<Msg, R>;
    readonly disabled?: boolean | string | undefined;
}

interface Builder {
    readonly tag: string;
    readonly elementAttrs: Readonly<Record<string, string>>;
    attr(name: string, value: string | undefined): Builder;
    children(...inputs: readonly View.Input<unknown, unknown>[]): View.Content<unknown, unknown>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isControl = ({ elementAttrs, tag }: Builder) => rolesNamedByContent.has(elementAttrs['role'] ?? tag);

function ListItem<Msg, R = never>(h: Html.H<Msg>, item: ListItem<Msg, R>): View.WithRequirements<Html.H<Msg>['div'], R>;
function ListItem<Msg, E extends Builder & View.BuilderRef<Msg, unknown>, R = never>(h: Html.H<Msg>, item: ListItem<Msg, R>, element: E, labelElement?: Builder & View.BuilderRef<Msg, R>): View.WithRequirements<E, R>;
function ListItem<Msg>(h: Html.H<Msg>, { label, description, leading, trailing, disabled = false }: ListItem<Msg, unknown>, element: Builder = decorate(h.div, 'item'), labelElement: Builder = h.span): unknown {
    const descriptions = [description, disabled].filter(Predicate.isString);
    const control = [labelElement, element].find(isControl);
    const describe = (builder: Builder) => (builder === control ? builder.attr('aria-description', descriptions.length === 0 ? undefined : descriptions.join(', ')).attr('aria-disabled', disabled === false ? undefined : 'true') : builder);
    const drawSlot = (part: string, content: View.Input<unknown, unknown>) => Array.match(View.children([content]), { onEmpty: () => undefined, onNonEmpty: (nodes) => View.withContent(h.span.key(part).class(`part-${part}`), nodes) });
    const texts = [
        decorate(describe(labelElement), 'label').children(label),
        ...descriptions.map((text, index) =>
            decorate(h.span, 'description')
                .key(`${index}`)
                .attr('aria-hidden', control === undefined ? undefined : 'true')
                .children(text),
        ),
    ];
    return describe(element).children(drawSlot('leading', leading), texts.length > 1 ? drawSlot('text', texts) : texts, drawSlot('trailing', trailing));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ListItem };
