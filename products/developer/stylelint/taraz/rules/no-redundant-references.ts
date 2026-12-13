import { type ComponentValue, isFunctionNode } from '@csstools/css-parser-algorithms';
import { isTokenCloseParen } from '@csstools/css-tokenizer';
import { Option } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const variable = (item: ComponentValue) => (Value.isCall('var')(item) && isTokenCloseParen(item.endToken) ? Value.variable(item) : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRedundantReferences = LintRule.make(import.meta.url, {
    messages: {
        repeatedFallback: (name: string) => `Fallback repeats the lookup of "${name}", keep one var()`,
        localForward: (name: string, target: string) => `Local custom property "${name}" forwards "${target}", read the source directly`,
    },
    options: {},
    check: ({ sheet }) => [
        ...sheet.declarations
            .values()
            .filter(({ value }) => value.includes(',') && (value.includes('--') || value.includes('\\')))
            .flatMap((node) => {
                const value = Value.parsed(node);
                return Value.collect(value.nodes, (item) => {
                    const lookup = variable(item);
                    const parts = Value.significant(lookup?.fallback ?? []);
                    const [fallback] = parts;
                    const name = Option.getOrUndefined(lookup?.target ?? Option.none())?.name;
                    return name !== undefined && parts.length === 1 && fallback !== undefined && Option.exists(variable(fallback)?.target ?? Option.none(), (target) => target.name === name) ? { emit: [{ node, message: 'repeatedFallback' as const, args: [name] as const, span: value.at(Value.span(fallback)) }] } : {};
                });
            }),
        ...sheet.atRules
            .values()
            .filter(Sheet.at('function'))
            .filter((node) => node.nodes?.every((item) => item.type === 'decl' || item.type === 'comment') === true)
            .flatMap((node) =>
                Option.toArray(Sheet.signature(node)).flatMap(({ parameters }) => {
                    const names = new Set(parameters.map((parameter) => parameter.getName()));
                    const declarations = Sheet.declarations(node);
                    const locals = Map.groupBy(
                        declarations.flatMap((decl) => Option.toArray(Sheet.customProperty(decl)).map((name) => ({ name, decl }))),
                        ({ name }) => name,
                    );
                    const calls = declarations.flatMap((decl) => Value.collect(Value.of(decl), (item) => (isFunctionNode(item) ? { emit: [{ call: item, lookup: variable(item), decl }] } : {})));
                    const references = new Set(calls.flatMap(({ lookup }) => Option.toArray(lookup?.target ?? Option.none()).map(({ name }) => name)));
                    const dependent = new Set(calls.flatMap(({ lookup, decl }) => (lookup === undefined ? [] : [decl])));
                    const sources = new Set([...names.values().filter((name) => !locals.has(name)), ...locals.entries().flatMap(([name, entries]) => (entries.length === 1 && !entries.some(({ decl }) => dependent.has(decl)) ? [name] : []))]);
                    return calls.some(({ call, lookup }) => call.getName().startsWith('--') || Value.isCall('style')(call) || (Value.isCall('var')(call) && (lookup === undefined || Option.isNone(lookup.target))))
                        ? []
                        : locals
                              .entries()
                              .flatMap(([name, entries]) => {
                                  const [value] = entries.length === 1 && !names.has(name) && references.has(name) ? entries.map(({ decl }) => Value.parsed(decl)) : [];
                                  const parts = Value.significant(value?.nodes ?? []);
                                  const [part] = parts;
                                  const lookup = parts.length === 1 && part !== undefined ? variable(part) : undefined;
                                  const target = Option.getOrUndefined(lookup?.target ?? Option.none())?.name;
                                  return value !== undefined && part !== undefined && lookup?.fallback === undefined && target !== undefined && sources.has(target) ? [{ node: value.node, message: 'localForward' as const, args: [name, target] as const, span: value.at(Value.span(part)) }] : [];
                              })
                              .toArray();
                }),
            ),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRedundantReferences };
