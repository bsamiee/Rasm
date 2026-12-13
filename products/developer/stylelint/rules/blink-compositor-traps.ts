import { isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumber, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Effect, Filter, Option, pipe, type Predicate, Record, Schema, Struct } from 'effect';
import { type Declaration, type Node, type Root, Rule } from 'postcss';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Scope = { readonly root: Root; readonly sheet: ReturnType<typeof Sheet.index>; readonly resolved: ReturnType<typeof Sheet.resolve>; readonly sharedSheet: Predicate.Predicate<string> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MESSAGES = {
    nestedBackdropFilter: (ancestorProp: string) => `Nested backdrop-filter inside ancestor "${ancestorProp}" breaks Blink compositor readback; isolate blur on ::before/::after`,
    shadowRootAtProperty: (prop: string) => `@property "${prop}" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet`,
    unboundedFieldSizing: () => `"field-sizing: content" without a definite size or max-size allows unbounded input expansion`,
    startingStyleDiscrete: (prop: string) => `@starting-style transitions discrete property "${prop}" without "allow-discrete"`,
    scrollStateWithoutContainer: () => `Unnamed @container scroll-state() has no matching "container-type: scroll-state" declaration`,
} as const;
const INERT = new Set(['none', 'normal', 'auto', 'fit-content', 'max-content', 'min-content', 'stretch', 'initial', 'inherit', 'unset', 'revert', 'revert-layer']);
const WORKAROUND_PSEUDOS = new Set(['::before', '::after', ':before', ':after']);
const COMPOSITED_HINTS = new Set(['transform', 'opacity', 'filter', 'backdrop-filter', 'clip-path', 'mask', 'mask-image', 'mix-blend-mode']);
const ISOLATING_CONTAIN = new Set(['paint', 'strict', 'content']);
const SIZE_PROPS = new Set(['inline-size', 'block-size', 'width', 'height', 'max-inline-size', 'max-block-size', 'max-width', 'max-height']);
const TRANSITION_PROPS = new Set(['transition', 'transition-property']);
const DISCRETE_PROPS = new Set(['display', 'overlay', 'content-visibility']);
const CONNECTIVES = new Set(['not', 'and', 'or']);
const ANIMATION_PROPS = new Set(['animation', 'animation-name']);

// --- [MODELS] --------------------------------------------------------------------------

const Toggle = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDefinite = (decl: Declaration): boolean => pipe(Value.significant(Value.of(decl)), (nodes) => !(nodes.length === 1 && nodes.every((node) => Option.exists(Value.ident(node), (name) => INERT.has(name)))));

const fades = (decl: Declaration): boolean => Value.idents(decl).has('opacity');

const keyframed = (decl: Declaration, sheet: Scope['sheet']): boolean =>
    pipe(Value.idents(decl), (names) =>
        sheet.atRules
            .filter((atRule) => Sheet.isKeyframes(atRule) && names.has(atRule.params.trim().toLowerCase()))
            .flatMap((atRule) => (atRule.nodes ?? []).flatMap((stop) => (stop instanceof Rule ? Sheet.declarations(stop) : [])))
            .some((frame) => !ANIMATION_PROPS.has(frame.prop.toLowerCase()) && isolates(frame, sheet)),
    );

const isolates = (decl: Declaration, sheet: Scope['sheet']): boolean => ISOLATING[decl.prop.toLowerCase()]?.(decl, sheet) === true;

const ISOLATING: Record.ReadonlyRecord<string, (decl: Declaration, sheet: Scope['sheet']) => boolean> = {
    'backdrop-filter': isDefinite,
    filter: isDefinite,
    mask: isDefinite,
    'mask-image': isDefinite,
    'mask-border': isDefinite,
    'clip-path': isDefinite,
    'mix-blend-mode': isDefinite,
    opacity: (decl) => Value.of(decl).some((node) => isTokenNode(node) && ((isTokenNumber(node.value) && node.value[4].value < 1) || (isTokenPercentage(node.value) && node.value[4].value < 100))),
    transition: fades,
    'transition-property': fades,
    animation: keyframed,
    'animation-name': keyframed,
    'will-change': (decl) => !Value.idents(decl).isDisjointFrom(COMPOSITED_HINTS),
    contain: (decl) => !Value.idents(decl).isDisjointFrom(ISOLATING_CONTAIN),
};

const ARMS: Record.ReadonlyRecord<keyof typeof MESSAGES, (scope: Scope) => readonly { readonly [K in keyof typeof MESSAGES]: { readonly node: Node; readonly message: K; readonly args: Readonly<Parameters<(typeof MESSAGES)[K]>> } }[keyof typeof MESSAGES][]> = {
    nestedBackdropFilter: ({ sheet }) =>
        sheet.declarations
            .filter((decl) => decl.prop.toLowerCase() === 'backdrop-filter' && isDefinite(decl))
            .flatMap((decl) =>
                Sheet.owner(decl).pipe(
                    Option.flatMap((owner) =>
                        Array.findFirst(
                            Sheet.related(owner)
                                .enclosing.filter((outer) => !Selector.pseudos(outer).some((pseudo) => WORKAROUND_PSEUDOS.has(pseudo.value.toLowerCase())))
                                .flatMap(Sheet.declarations),
                            (outer) => isolates(outer, sheet),
                        ),
                    ),
                    Option.map((outer) => ({ node: decl, message: 'nestedBackdropFilter' as const, args: [outer.prop] as const })),
                    Option.toArray,
                ),
            ),
    shadowRootAtProperty: ({ root, sheet, sharedSheet }) =>
        sheet.shadow && !Option.exists(Option.fromNullishOr(root.source?.input.file), sharedSheet) ? sheet.atRules.filter(Sheet.at('property')).map((atRule) => ({ node: atRule, message: 'shadowRootAtProperty' as const, args: [Option.getOrElse(Sheet.propertyName(atRule), () => atRule.params.trim())] as const })) : [],
    unboundedFieldSizing: ({ sheet }) =>
        sheet.declarations
            .filter((decl) => decl.prop.toLowerCase() === 'field-sizing' && Value.idents(decl).has('content'))
            .flatMap((decl) =>
                Sheet.owner(decl).pipe(
                    Option.filter(
                        (owner) =>
                            !Sheet.related(owner)
                                .element.flatMap(Sheet.declarations)
                                .some((size) => SIZE_PROPS.has(size.prop.toLowerCase()) && isDefinite(size)),
                    ),
                    Option.map(() => ({ node: decl, message: 'unboundedFieldSizing' as const, args: [] as const })),
                    Option.toArray,
                ),
            ),
    startingStyleDiscrete: ({ sheet }) =>
        sheet.atRules.filter(Sheet.at('starting-style')).flatMap((atRule) =>
            pipe(
                Option.match(Sheet.owner(atRule), { onSome: Array.of, onNone: () => (atRule.nodes ?? []).filter((child): child is Rule => child instanceof Rule) }),
                (targets) => [...new Set(targets.flatMap((rule) => Sheet.related(rule).element))].flatMap(Sheet.declarations),
                (decls) =>
                    decls.some((decl) => decl.prop.toLowerCase() === 'transition-behavior' && Value.idents(decl).has('allow-discrete'))
                        ? []
                        : decls
                              .filter((decl) => TRANSITION_PROPS.has(decl.prop.toLowerCase()))
                              .flatMap((decl) => Value.split(Value.of(decl), 'comma'))
                              .filter((group) => !group.some((node) => Option.contains(Value.ident(node), 'allow-discrete')))
                              .flatMap((group) => Array.filterMap(group, Filter.fromPredicateOption(Value.ident))),
                (transitioned) => Array.findFirst(transitioned, (name) => DISCRETE_PROPS.has(name)),
                Option.map((prop) => ({ node: atRule, message: 'startingStyleDiscrete' as const, args: [prop] as const })),
                Option.toArray,
            ),
        ),
    scrollStateWithoutContainer: ({ sheet, resolved }) =>
        resolved.scrollStateContainer
            ? []
            : sheet.atRules
                  .filter(
                      (atRule) =>
                          Sheet.at('container')(atRule) &&
                          Value.collect(Value.of(atRule), (node) => (Value.isCall('scroll-state')(node) ? { emit: [node], recurse: false } : {})).length > 0 &&
                          !Array.head(Value.significant(Value.of(atRule))).pipe(
                              Option.flatMap(Value.ident),
                              Option.exists((name) => !CONNECTIVES.has(name)),
                          ),
                  )
                  .map((atRule) => ({ node: atRule, message: 'scrollStateWithoutContainer' as const, args: [] as const })),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const blinkCompositorTraps = LintRule.make({
    name: 'blink-compositor-traps',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/backdrop-filter',
    messages: MESSAGES,
    options: { ...Record.map(ARMS, () => Toggle), allowSharedSheets: LintRule.Patterns },
    compile: (options) => options,
    check: ({ root, sheet, resolved, options }) => Struct.keys(ARMS).flatMap((arm) => (options[arm] ? ARMS[arm]({ root, sheet, resolved, sharedSheet: options.allowSharedSheets }) : [])),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { blinkCompositorTraps };
