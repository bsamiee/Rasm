import { isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumber, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Effect, HashSet, Option, Record, Schema, Struct } from 'effect';
import type { Declaration } from 'postcss';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [VALUES] --------------------------------------------------------------------------

const MESSAGES = {
    nestedBackdropFilter: (ancestorProp: string) => `Nested backdrop-filter inside ancestor "${ancestorProp}" breaks Blink compositor readback; isolate blur on ::before/::after`,
    shadowRootAtProperty: (prop: string) => `@property "${prop}" inside Shadow DOM (:host) stylesheet is ignored or leaks globally in Blink; move to document stylesheet`,
    unboundedFieldSizing: () => `"field-sizing: content" without a definite size or max-size allows unbounded input expansion`,
    startingStyleDiscrete: (prop: string) => `@starting-style transitions discrete property "${prop}" without "allow-discrete"`,
    scrollStateWithoutContainer: () => `Unnamed @container scroll-state() has no matching "container-type: scroll-state" declaration`,
} as const;
const INERT = new Set(['none', 'normal', 'auto', 'fit-content', 'max-content', 'min-content', 'initial', 'inherit', 'unset', 'revert', 'revert-layer']);
const WORKAROUND_PSEUDOS = new Set(['::before', '::after', ':before', ':after']);
const SIZE_PROPS = new Set(['inline-size', 'block-size', 'width', 'height', 'max-inline-size', 'max-block-size', 'max-width', 'max-height']);
const DISCRETE_PROPS = new Set(['display', 'overlay', 'content-visibility']);
const CONNECTIVES = new Set(['not', 'and', 'or']);
const BACKDROP_ROOTS = new Set(['backdrop-filter', 'filter', 'mask', 'mask-image', 'mask-border', 'clip-path', 'mix-blend-mode']);
const DOCUMENT = new Set([':root']);
const AUTHOR_SIZED = new Set(['select']);
const OPACITY = new Set(['opacity']);
const HINTS: Record.ReadonlyRecord<string, ReadonlySet<string>> = { transition: OPACITY, 'transition-property': OPACITY, 'will-change': new Set([...BACKDROP_ROOTS, ...OPACITY]) };
const ANIMATIONS = new Set(['animation', 'animation-name']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDefinite = (decl: Declaration): boolean => Value.significant(Value.of(decl).nodes).some((node) => !Option.exists(Value.ident(node), (name) => INERT.has(name)));

const isIsolating = (decl: Declaration): boolean => {
    const property = Sheet.property(decl);
    const hints = HINTS[property];
    return (
        (BACKDROP_ROOTS.has(property) && isDefinite(decl)) ||
        (OPACITY.has(property) && Value.of(decl).nodes.some((node) => isTokenNode(node) && ((isTokenNumber(node.value) && node.value[4].value < 1) || (isTokenPercentage(node.value) && node.value[4].value < 100)))) ||
        (hints !== undefined && !Value.of(decl).idents.isDisjointFrom(hints))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const blinkCompositorTraps = LintRule.make(import.meta.url, {
    messages: MESSAGES,
    options: { ...Record.map(MESSAGES, () => Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true)))), allowSharedSheets: LintRule.Patterns },
    check: ({ root, sheet, registry, options, found }) => {
        const file = root.source?.input.file;
        const traps = {
            nestedBackdropFilter: () =>
                sheet
                    .declared('backdrop-filter')
                    .filter(isDefinite)
                    .flatMap((decl) => {
                        const owners = Array.fromOption(Selector.owner(decl));
                        const enclosing = owners.flatMap((owner) => sheet.related(owner).enclosing.filter((outer) => Selector.of(owner).descendsFrom(Selector.of(outer)) && !Selector.of(outer).has(WORKAROUND_PSEUDOS)));
                        const isolating = enclosing.flatMap(Sheet.declarations).find((outer) => {
                            const frames = ANIMATIONS.has(Sheet.property(outer)) ? sheet.keyframes.filter(({ params }) => Value.of(outer).idents.has(params.trim().toLowerCase())).flatMap(Sheet.descendants) : [];
                            return isIsolating(outer) || frames.some((frame) => frame.type === 'decl' && isIsolating(frame));
                        });
                        return isolating === undefined ? [] : [found('nestedBackdropFilter', decl, isolating.prop)];
                    }),
            shadowRootAtProperty: () =>
                (sheet.shadow && (file === undefined || !options.allowSharedSheets(file)) && !sheet.rules.some((rule) => Selector.of(rule).has(DOCUMENT)) ? sheet.at('property') : []).map((atRule) =>
                    found('shadowRootAtProperty', atRule, Option.getOrElse(Array.findFirst(Value.of(atRule).nodes, Value.dashed), () => ({ name: atRule.params.trim() })).name),
                ),
            unboundedFieldSizing: () =>
                sheet
                    .declared('field-sizing')
                    .filter(
                        (decl) =>
                            Value.of(decl).idents.has('content') &&
                            Option.exists(
                                Selector.owner(decl),
                                (owner) =>
                                    Selector.of(owner).subjects?.isSubsetOf(AUTHOR_SIZED) !== true &&
                                    !sheet
                                        .related(owner)
                                        .element.flatMap(Sheet.declarations)
                                        .some((size) => SIZE_PROPS.has(Sheet.property(size)) && isDefinite(size)),
                            ),
                    )
                    .map((decl) => found('unboundedFieldSizing', decl)),
            startingStyleDiscrete: () =>
                sheet.at('starting-style').flatMap((atRule) => {
                    const targets = Option.match(Selector.owner(atRule), { onSome: Array.of, onNone: () => (atRule.nodes ?? []).filter((child) => child.type === 'rule') });
                    const declarations = [...new Set(targets.flatMap((rule) => sheet.related(rule).element))].flatMap(Sheet.declarations);
                    return Sheet.transitions(declarations)
                        .flatMap(({ tokens }) => tokens.flatMap((token) => Array.fromOption(Value.ident(token))))
                        .filter((name) => DISCRETE_PROPS.has(name))
                        .slice(0, 1)
                        .map((name) => found('startingStyleDiscrete', atRule, name));
                }),
            scrollStateWithoutContainer: () =>
                [...new Set((HashSet.has(registry.containerTypes, 'scroll-state') ? [] : sheet.calls('scroll-state')).map(({ value }) => value))].flatMap(({ node, nodes }) =>
                    Sheet.isAt('container')(node) && Option.match(Value.ident(Value.significant(nodes)[0]), { onNone: () => true, onSome: (name) => CONNECTIVES.has(name) }) ? [found('scrollStateWithoutContainer', node)] : [],
                ),
        } satisfies Record.ReadonlyRecord<keyof typeof MESSAGES, () => readonly ReturnType<typeof found>[]>;
        return Struct.keys(traps).flatMap((trap) => (options[trap] ? traps[trap]() : []));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { blinkCompositorTraps };
