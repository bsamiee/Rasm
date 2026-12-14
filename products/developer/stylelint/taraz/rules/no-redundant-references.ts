import { type ComponentValue, isFunctionNode } from '@csstools/css-parser-algorithms';
import { Array, Option } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const repeated = Template.table([
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name))', replace: 'var(@custom-property-name)' },
    { message: 'repeatedFallback', find: 'var(@custom-property-name, var(@custom-property-name, @declaration-value))', replace: 'var(@custom-property-name, @declaration-value)' },
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (node: ComponentValue | undefined) => (isFunctionNode(node) && Value.isCall('var')(node) ? Value.variable(node) : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRedundantReferences = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        repeatedFallback: (name: string) => `Fallback repeats the lookup of "${name}", keep one var()`,
        localForward: (name: string, target: string) => `Local custom property "${name}" forwards "${target}", read the source directly`,
    },
    options: {},
    check: ({ sheet, lexer, found }) => [
        ...sheet.calls('var').flatMap(({ value, call }) =>
            Array.fromOption(repeated(value, call, lexer)).map(({ message, bindings, edits }) => {
                const [fallback = call] = Value.significant(Value.variable(call).fallback ?? []);
                return found(message, value.at(Value.span(fallback), edits), Value.text(bindings.get('custom-property-name')?.nodes ?? []));
            }),
        ),
        ...sheet.at('function').flatMap((node) => {
            const flat = node.nodes?.every(({ type }) => type === 'decl' || type === 'comment') === true;
            const declarations = flat ? Sheet.declarations(node) : [];
            const parameters = new Set(Array.fromOption(Sheet.signature(Value.of(node))).flatMap((signature) => signature.parameters.map((parameter) => parameter.getName())));
            const calls = declarations.flatMap((decl) => Value.calls(Value.of(decl).nodes).map((call) => ({ call, value: Value.of(decl) })));
            const dynamic = calls.some(({ call }) => Value.callee(call)?.startsWith('--') === true || Value.isCall('style')(call) || (Value.isCall('var')(call) && Option.isNone(Value.variable(call).target)));
            const reads = Map.groupBy(
                calls.flatMap(({ call, value }) => Array.fromOption(read(call)?.target ?? Option.none()).map((target) => ({ ...target, value }))),
                ({ name }) => name,
            );
            const locals = Map.groupBy(dynamic ? [] : declarations.filter(Sheet.isCustom), Sheet.property);
            const sources = new Set([...parameters].filter((name) => !locals.has(name)).concat([...locals].flatMap(([name, [decl, ...others]]) => (decl !== undefined && others.length === 0 && !Value.calls(Value.of(decl).nodes).some(Value.isCall('var')) ? [name] : []))));
            return [...locals].flatMap(([name, entries]) => {
                const uses = reads.get(name) ?? [];
                return (entries.length === 1 && !parameters.has(name) && uses.length > 0 ? entries : []).flatMap((decl) => {
                    const value = Value.of(decl);
                    const [part, ...rest] = Value.significant(value.nodes);
                    const lookup = rest.length === 0 ? read(part) : undefined;
                    const targets = lookup?.fallback === undefined ? Array.fromOption(lookup?.target ?? Option.none()) : [];
                    return targets.flatMap((target) => {
                        const text = value.source.slice(target.span.start, target.span.end);
                        const fix = {
                            node,
                            apply: () => {
                                uses.forEach((use) => {
                                    use.value.edit([{ ...use.span, text }]);
                                });
                                decl.remove();
                            },
                        };
                        return sources.has(target.name) && part !== undefined ? [found('localForward', { ...value.at(Value.span(part)), fix }, name, target.name)] : [];
                    });
                });
            });
        }),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRedundantReferences };
