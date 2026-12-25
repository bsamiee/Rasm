import type { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Match, Predicate, type Record } from 'effect';
import { View } from 'effect/ui';
import type { Theme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const presenceParts: ReadonlySet<string> = new Set([
    ...['AlertDialog', 'Autocomplete', 'Combobox', 'ContextMenu', 'Dialog', 'Drawer', 'Menu', 'NavigationMenu', 'Popover', 'PreviewCard', 'Select'].map((component) => `${component}-popup`),
    ...['AccordionItem', 'Collapsible', 'Tabs'].map((component) => `${component}-panel`),
    'DatePicker-positioner',
    'RadioGroup-indicator',
    'ToastProvider-root',
    'Tooltip-positioner',
]);

const options = ['size', 'tone', 'variant', 'density', 'scheme'] as const satisfies readonly (keyof Style)[];

const componentPart = /^[A-Z][^\-]*-(?<part>.+)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Rows<
    Table extends string,
    Rules = {
        [Key in keyof Theme | 'base']: Key extends `site:${string}` & keyof Theme
            ? NonNullable<Theme[Key]> extends { readonly '~rules'?: infer Site }
                ? Site
                : never
            : Key extends 'base'
              ? typeof Theme.base & { readonly color: { readonly tones: Readonly<Record<'neutral' | (typeof ColorScheme.Tone)['Type'], unknown>> } }
              : never;
    }[keyof Theme | 'base'],
> = Rules extends Readonly<Record<Table, infer Value>> ? Value : never;

type Names<Value> = Value extends unknown ? keyof Value & string : never;

interface Style {
    readonly size?: Names<Rows<'sizes'>> | undefined;
    readonly tone?: Names<Rows<'tones', Rows<'color'>>> | undefined;
    readonly variant?: Names<Rows<'variants'>> | undefined;
    readonly density?: Names<Rows<'densities'>> | undefined;
    readonly scheme?: 'light' | 'dark' | undefined;
}

type PartRow<Name extends string, Table = Rows<'parts'>> = Table extends Readonly<Record<Name, infer Row>> ? Row : never;

type Choice<Row, Option extends string> = Row extends Readonly<Record<Option, readonly (infer Value)[]>> ? Value : never;

type StyleOptions<Name extends string = never> = Style & { readonly [Option in Exclude<Names<PartRow<Name>>, keyof Style>]?: Choice<PartRow<Name>, Option> | undefined };

type Builder = View.ElementBuilder<unknown, unknown, unknown, unknown>;

type NonElement = { readonly attr?: never };

type Component = NonElement & ((h: never, options: never) => unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const addParts = (builder: Builder, tokens: readonly string[]): Builder => {
    const classes = builder.elementAttrs['class']?.split(' ') ?? [];
    return builder.attrs({ class: Array.dedupe([...classes, ...tokens.map((token) => `part-${token}`)]).join(' '), ...(tokens.some((token) => presenceParts.has(token)) && { 'data-presence': '' }) });
};

const nameParts = <Parts extends object>(parts: Parts, component: string): Parts => {
    const name = (value: unknown, part: string) => (View.isElementBuilder(value) ? addParts(value, [part, `${component}-${part}`]) : value);
    const nameInput = (input: unknown, part: string) => (Predicate.hasProperty(input, 'element') && View.isElementBuilder(input.element) ? Object.fromEntries(Object.entries<unknown>({ ...input }).map(([key, entry]) => [key, name(entry, key === 'element' ? part : key)])) : name(input, part));
    const nameRecord = (value: unknown) => (Predicate.isObject(value) && Object.values(value).some(Predicate.isFunction) ? nameParts(value, component) : value);
    const nameNested = (value: unknown, part: string) => (Array.isArray(value) ? value.map((entry: unknown) => nameValue(entry, part)) : nameRecord(value));
    const nameValue = (value: unknown, part: string): unknown => (Predicate.isFunction(value) ? (input: unknown, ...rest: readonly unknown[]): unknown => Reflect.apply(value, undefined, [nameInput(input, part), ...rest]) : nameNested(value, part));
    return new Proxy(parts, { get: (target, key, receiver): unknown => (Predicate.isString(key) ? nameValue(Reflect.get(target, key, receiver), key) : Reflect.get(target, key, receiver)) });
};

const readComponentName = (target: object): string => (Predicate.hasProperty(target, 'definition') && Predicate.hasProperty(target.definition, 'name') && Predicate.isString(target.definition.name) ? target.definition.name : '');

function decoratePart<B extends View.PartTarget<string>, const Name extends Names<Rows<'parts'> | Rows<'text'>> | Capitalize<string>>(element: B, name: Name, options?: StyleOptions<Name>): ReturnType<B['attr']>;
function decoratePart<C extends Component & { readonly definition: { readonly name: string } }>(component: C): C;
function decoratePart<C extends Component>(component: C, name: string): C;
function decoratePart<Parts extends NonElement & Readonly<Record<string, unknown>>>(parts: Parts, name: string): Parts;
function decoratePart(target: object, name = readComponentName(target), chosenOptions: object = {}): unknown {
    return Match.value(target).pipe(
        Match.when(View.isElementBuilder, (element) => {
            const attributes = Object.entries<string | undefined>({ ...chosenOptions }).flatMap(([option, value]) => Array.fromNullishOr(value).map((attribute) => [`data-${option}`, attribute] as const));
            return addParts(element, [...Array.fromNullishOr(componentPart.exec(name)?.groups?.['part']), name]).attrs(Object.fromEntries(attributes));
        }),
        Match.when(Predicate.isFunction, (kit) => new Proxy(kit, { apply: (component, self, [h, props]: [h: unknown, props: { readonly view: (parts: object) => unknown }]): unknown => Reflect.apply(component, self, [h, { ...props, view: (parts: object) => props.view(nameParts(parts, name)) }]) })),
        Match.orElse((parts) => nameParts(parts, name)),
    );
}

const decorate = Object.assign(decoratePart, { options });

// --- [EXPORTS] -------------------------------------------------------------------------

export { decorate, type StyleOptions };
