import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Match, Predicate, type Record } from 'effect';
import { View } from 'effect/ui';
import type { Theme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const awaited: ReadonlySet<string> = new Set([
    ...['AlertDialog', 'Autocomplete', 'Combobox', 'ContextMenu', 'Dialog', 'Drawer', 'Menu', 'NavigationMenu', 'Popover', 'PreviewCard', 'Select'].map((component) => `${component}-popup`),
    ...['AccordionItem', 'Collapsible', 'Tabs'].map((component) => `${component}-panel`),
    'DatePicker-positioner',
    'RadioGroup-indicator',
    'ToastProvider-root',
    'Tooltip-positioner',
]);

const componentPart = /^[A-Z][^\-]*-(?<part>.+)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Rows<
    Table extends string,
    Own = {
        [Key in keyof Theme | 'base']: Key extends `site:${string}` & keyof Theme
            ? NonNullable<Theme[Key]> extends { readonly '~rules'?: infer Site }
                ? Site
                : never
            : Key extends 'base'
              ? typeof Theme.base & { readonly color: { readonly tones: Readonly<Record<'neutral' | (typeof ColorScheme.Tone)['Type'], unknown>> } }
              : never;
    }[keyof Theme | 'base'],
> = Own extends Readonly<Record<Table, infer Held>> ? Held : never;

type Names<Held> = Held extends unknown ? keyof Held & string : never;

interface StyleOptions {
    readonly size?: Names<Rows<'sizes'>> | undefined;
    readonly tone?: Names<Rows<'tones', Rows<'color'>>> | undefined;
    readonly variant?: Names<Rows<'variants'>> | undefined;
    readonly density?: Names<Rows<'densities'>> | undefined;
    readonly scheme?: 'light' | 'dark' | undefined;
}

type Choices<Name extends string, Held = Rows<'parts'>> = Held extends Readonly<Record<Name, infer Row>> ? { readonly [Key in Exclude<keyof Row, keyof StyleOptions>]?: (Row[Key] extends readonly (infer Value)[] ? Value : never) | undefined } : never;

type Builder = View.ElementBuilder<unknown, unknown, unknown, unknown>;

type Plain = { readonly attr?: never };

type Component = Plain & ((h: never, options: never) => unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const mark = (builder: Builder, tokens: readonly string[]): Builder => {
    const held = builder.elementAttrs['part']?.split(' ') ?? [];
    return builder.attrs({ part: Array.dedupe([...held, ...tokens]).join(' '), ...(tokens.some((token) => awaited.has(token)) && { 'data-presence': '' }) });
};

const nameParts = <Parts extends object>(parts: Parts, component: string): Parts => {
    const name = (value: unknown, part: string) => (View.isElementBuilder(value) ? mark(value, [part, `${component}-${part}`]) : value);
    const nameInput = (input: unknown, part: string) => (Predicate.hasProperty(input, 'element') && View.isElementBuilder(input.element) ? Object.fromEntries(Object.entries<unknown>({ ...input }).map(([key, entry]) => [key, name(entry, key === 'element' ? part : key)])) : name(input, part));
    const nameRecord = (value: unknown) => (Predicate.isObject(value) && Object.values(value).some(Predicate.isFunction) ? nameParts(value, component) : value);
    const nameNested = (value: unknown, part: string) => (Array.isArray(value) ? value.map((entry: unknown) => visit(entry, part)) : nameRecord(value));
    const visit = (value: unknown, part: string): unknown => (Predicate.isFunction(value) ? (input: unknown, ...rest: readonly unknown[]): unknown => Reflect.apply(value, undefined, [nameInput(input, part), ...rest]) : nameNested(value, part));
    return new Proxy(parts, { get: (target, key, receiver): unknown => (Predicate.isString(key) ? visit(Reflect.get(target, key, receiver), key) : Reflect.get(target, key, receiver)) });
};

const nameOf = (target: object): string => (Predicate.hasProperty(target, 'definition') && Predicate.hasProperty(target.definition, 'name') && Predicate.isString(target.definition.name) ? target.definition.name : '');

function decorate<B extends View.PartTarget<string>, const Name extends Names<Rows<'parts'> | Rows<'text'>>>(element: B, name: Name, options?: StyleOptions & ([Choices<Name>] extends [never] ? unknown : Choices<Name>)): ReturnType<B['attr']>;
function decorate<C extends Component & { readonly definition: { readonly name: string } }>(component: C): C;
function decorate<C extends Component>(component: C, name: string): C;
function decorate<Parts extends Plain>(parts: Parts, name: string): Parts;
function decorate(target: object, name = nameOf(target), options: object = {}): unknown {
    return Match.value(target).pipe(
        Match.when(View.isElementBuilder, (element) => {
            const looks = Object.entries<string | undefined>({ ...options }).flatMap(([option, value]) => Array.fromNullishOr(value).map((held) => [`data-${option}`, held] as const));
            return mark(element, [...Array.fromNullishOr(componentPart.exec(name)?.groups?.['part']), name]).attrs(Object.fromEntries(looks));
        }),
        Match.when(Predicate.isFunction, (component) => new Proxy(component, { apply: (draw, self, [h, given]: [h: unknown, given: { readonly view: (parts: object) => unknown }]): unknown => Reflect.apply(draw, self, [h, { ...given, view: (parts: object) => given.view(nameParts(parts, name)) }]) })),
        Match.orElse((parts) => nameParts(parts, name)),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { decorate, type StyleOptions };
