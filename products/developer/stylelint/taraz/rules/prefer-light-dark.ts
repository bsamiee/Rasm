import type { ComponentValue } from '@csstools/css-parser-algorithms';
import type { DSNode } from 'css-tree';
import { Array, Option } from 'effect';
import type { Declaration } from 'postcss';
import type { PostcssResult } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIGHT_PROP = /^(?<stem>--.+)-light$/u;
const ADAPTIVE = new Set(['color', 'image']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (result: PostcssResult, values: readonly (readonly ComponentValue[])[]): boolean => ADAPTIVE.values().some((type) => values.every((nodes) => Value.matches(result, type, nodes)));

const propertyType = (node: DSNode | null | undefined): Option.Option<string> =>
    Option.match(Option.fromNullishOr(node), {
        onNone: Option.none,
        onSome: (syntax): Option.Option<string> =>
            syntax.type === 'Type' ? Option.liftPredicate(syntax.name, (name) => ADAPTIVE.has(name)) : Option.flatMap(syntax.type === 'Group' && syntax.terms.length === 1 ? Array.head(syntax.terms) : Option.liftPredicate(syntax, (part) => part.type === 'Multiplier').pipe(Option.map(({ term }) => term)), propertyType),
    });

const adaptive = (result: PostcssResult, decl: Declaration, values: readonly (readonly ComponentValue[])[]): boolean =>
    alternatives(result, values) ||
    Value.lexer(result).pipe(
        Option.flatMap((lexer) => propertyType(lexer.getProperty(decl.prop)?.syntax)),
        Option.exists((type) => values.every((nodes) => Value.matches(result, type, nodes) || (Value.significant(nodes).length > 0 && Value.significant(nodes).every(Value.isCall('var'))))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferLightDark = LintRule.make(import.meta.url, {
    messages: {
        scheme: '"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme"',
        pair: (stem: string) => `Combine "${stem}-light" and "${stem}-dark" through "${stem}: light-dark(<light>, <dark>)"`,
    },
    options: {},
    check: ({ result, sheet }) => {
        const features = sheet
            .mediaFeatures()
            .filter(
                ({ node, feature }) =>
                    (node.type === 'decl' || Sheet.at('media')(node)) &&
                    feature.getName().toLowerCase() === 'prefers-color-scheme' &&
                    !Sheet.ancestors(node).some((ancestor) => Sheet.at('supports')(ancestor) && Value.collect(Value.of(ancestor).nodes, (part) => (Value.isCall('light-dark')(part) ? { emit: [part], recurse: false } : {})).length > 0),
            );
        const media = new Set(features.map(({ node }) => node).filter(Sheet.at('media')));
        const affects = new Set(
            (media.size === 0 ? [] : sheet.declarations).flatMap((decl) => {
                const guarded = Sheet.ancestors(decl).filter((ancestor) => ancestor.type === 'atrule' && media.has(ancestor));
                return guarded.length > 0 && adaptive(result, decl, [Value.of(decl).nodes]) ? guarded : [];
            }),
        );
        return [
            ...features
                .filter(({ node }) =>
                    node.type === 'decl'
                        ? Option.exists(Array.head(Value.significant(Value.of(node).nodes)), (part) => {
                              const branches = Value.isCall('if')(part) ? Value.branches(part) : [];
                              return (
                                  branches.length > 1 &&
                                  adaptive(
                                      result,
                                      node,
                                      branches.map(({ value }) => value),
                                  )
                              );
                          })
                        : affects.has(node),
                )
                .map(({ node, feature }) => ({ node, message: 'scheme' as const, args: [] as const, span: Value.of(node).at(Value.span(feature)) })),
            ...sheet.containers.flatMap((container) => {
                const declarations = Sheet.declarations(container);
                const props = Map.groupBy(
                    declarations.flatMap((decl) => Option.toArray(Sheet.customProperty(decl)).map((prop) => ({ prop, decl }))),
                    ({ prop }) => prop,
                );
                return props
                    .entries()
                    .flatMap(([prop, [light]]) =>
                        Array.fromNullishOr(LIGHT_PROP.exec(prop)?.groups?.['stem']).flatMap((stem) => {
                            const [dark] = props.get(`${stem}-dark`) ?? [];
                            return light !== undefined && dark !== undefined && !props.has(stem) && alternatives(result, [Value.of(light.decl).nodes, Value.of(dark.decl).nodes]) && props.get(prop)?.length === 1 && props.get(`${stem}-dark`)?.length === 1
                                ? [{ node: light.decl, message: 'pair' as const, args: [stem] as const }]
                                : [];
                        }),
                    )
                    .toArray();
            }),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferLightDark };
