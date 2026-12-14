import { type ComponentValue, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { Array, Option } from 'effect';
import type { AtRule } from 'postcss';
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

const isDynamic = (call: ComponentValue): boolean => Value.callee(call)?.startsWith('--') === true || Value.isCall('style')(call) || (Value.isCall('var')(call) && Option.isNone(Value.variable(call).target));

const forwards = (body: AtRule, parameters: ReadonlySet<string>) => {
    const declarations = Sheet.declarations(body);
    const calls = declarations.flatMap((decl) => Value.calls(Value.of(decl).nodes).map((call) => ({ call, value: Value.of(decl) })));
    const reads = Map.groupBy(
        calls.flatMap(({ call, value }) => Array.fromOption(read(call)?.target ?? Option.none()).map((target) => ({ ...target, value }))),
        ({ name }) => name,
    );
    const locals = Map.groupBy(declarations.filter(Sheet.isCustom), Sheet.property);
    const isSource = (name: string): boolean => (locals.has(name) ? locals.get(name)?.length === 1 && !Value.calls(Value.of(locals.get(name)?.[0] ?? body).nodes).some(Value.isCall('var')) : parameters.has(name));
    return calls.some(({ call }) => isDynamic(call))
        ? []
        : [...locals].flatMap(([name, [decl, ...others]]) => {
              const value = Value.of(decl ?? body);
              const [part, ...rest] = Value.significant(value.nodes);
              const lookup = rest.length === 0 ? read(part) : undefined;
              const uses = reads.get(name) ?? [];
              return part !== undefined && others.length === 0 && !parameters.has(name) && uses.length > 0 && lookup?.fallback === undefined ? Array.fromOption(lookup?.target ?? Option.none()).flatMap((target) => (isSource(target.name) ? [{ name, target, value, part, uses }] : [])) : [];
          });
};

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
        ...sheet
            .at('function')
            .filter(({ nodes }) => nodes?.every(({ type }) => type === 'decl' || type === 'comment') === true)
            .flatMap((node) =>
                Array.fromOption(Sheet.signature(Value.of(node))).flatMap(({ parameters }) =>
                    forwards(node, new Set(parameters.map((parameter) => parameter.getName()))).map(({ name, target, value, part, uses }) =>
                        found(
                            'localForward',
                            {
                                ...value.at(Value.span(part)),
                                fix: {
                                    node,
                                    apply: () => {
                                        uses.forEach((use) => {
                                            use.value.edit([{ ...use.span, text: value.source.slice(target.span.start, target.span.end) }]);
                                        });
                                        value.node.remove();
                                    },
                                },
                            },
                            name,
                            target.name,
                        ),
                    ),
                ),
            ),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRedundantReferences };
