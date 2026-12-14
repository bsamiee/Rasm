import { type ComponentValue, type FunctionNode, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDelim, isTokenDimension } from '@csstools/css-tokenizer';
import type { Lexer } from 'css-tree';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Message = 'rejectedAutoRepeat' | 'rejectedFlex';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AXES = { columns: ['grid-template-columns', 'grid-auto-columns'], rows: ['grid-template-rows', 'grid-auto-rows'] } as const;
const AUTO_REPEAT = new Set(['auto-fill', 'auto-fit']);
const SUBSTITUTIONS = new Set(['attr', 'env', 'var']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSize =
    (type: 'flex' | 'length', accepts: (size: number) => boolean) =>
    (bindings: ReadonlyMap<string, { readonly nodes: readonly ComponentValue[] }>, lexer: Lexer): boolean => {
        const [size] = Value.simplify(bindings.get(type)?.nodes ?? []);
        return isTokenNode(size) && isTokenDimension(size.value) && accepts(size.value[4].value) && Value.matches(lexer, type, [size]);
    };

const flexible = Template.table<Message>([{ message: 'rejectedFlex', find: '@flex', replace: 'minmax(0, @flex)', where: isSize('flex', (size) => size >= 0) }]);

const isFixed = isSize('length', (size) => size > 0);
const repeated: typeof flexible = Template.table<Message>([
    { message: 'rejectedAutoRepeat', find: 'minmax(@length, @declaration-value)', replace: 'minmax(min(100%, @length), @declaration-value)', where: isFixed },
    { message: 'rejectedAutoRepeat', find: '@length', replace: 'min(100%, @length)', where: isFixed },
]);

const alternatives = (fn: FunctionNode): readonly (readonly ComponentValue[])[] => [...(Value.isCall('if')(fn) ? Value.branches(fn).map(({ value }) => value) : []), ...(SUBSTITUTIONS.has(Value.callee(fn) ?? '') ? Array.fromNullishOr(Value.variable(fn).fallback) : [])];

const isAutoRepeat = ([count = []]: readonly (readonly ComponentValue[])[]): boolean => Option.exists(Value.ident(Value.significant(count)[0]), (name) => AUTO_REPEAT.has(name));

// --- [COMPOSITION] ---------------------------------------------------------------------

const gridMinmax = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        rejectedFlex: (track: string) => `Unexpected track size "${track}" outside minmax(). Use "minmax(0, ${track})" to prevent intrinsic min-content overflow`,
        rejectedAutoRepeat: (track: string) => `Unexpected fixed minimum in "${track}" inside auto-fill/auto-fit repeat(). Wrap minimum in min(100%, ...) to prevent narrow-container overflow`,
    },
    options: {
        axes: Schema.Literals(Struct.keys(AXES)).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(Struct.keys(AXES)))),
        ignoreSelectors: LintRule.Patterns,
    },
    check: ({ sheet, options, lexer, found }) => {
        const axes = new Set(options.axes);
        const tracks = (value: Value, nodes: readonly ComponentValue[], rows: typeof flexible = flexible): readonly ReturnType<typeof found>[] =>
            Value.significant(nodes).flatMap((node) =>
                Option.match(rows(value, node, lexer), {
                    onSome: ({ message, edits }) => [found(message, value.at(Value.span(node), edits), node.toString())],
                    onNone: () => (isFunctionNode(node) ? nested(value, node, rows) : []),
                }),
            );
        const nested = (value: Value, fn: FunctionNode, rows: typeof flexible): ReturnType<typeof tracks> => {
            const args = Value.args(fn);
            return Value.isCall('repeat')(fn) ? tracks(value, args[1] ?? [], isAutoRepeat(args) ? repeated : flexible) : [...(rows === repeated && Value.isCall('minmax')(fn) ? args.slice(0, 1) : []), ...alternatives(fn)].flatMap((nodes) => tracks(value, nodes, rows));
        };
        const shorthand = (value: Value, nodes: readonly ComponentValue[]): ReturnType<typeof tracks> => {
            const slash = nodes.findIndex((node) => isTokenNode(node) && isTokenDelim(node.value) && node.value[4].value === '/');
            const [only, ...others] = Value.significant(nodes);
            const branches = slash === -1 && others.length === 0 && isFunctionNode(only) ? alternatives(only) : [];
            const [rows, columns] = slash === -1 ? [nodes, []] : [nodes.slice(0, slash), nodes.slice(slash + 1)];
            return branches.length > 0 ? branches.flatMap((branch) => shorthand(value, branch)) : [...tracks(value, axes.has('rows') ? rows : []), ...tracks(value, axes.has('columns') ? columns : [])];
        };
        return Iterator.concat(
            sheet.declared('grid', 'grid-template').map((decl) => [decl, shorthand] as const),
            sheet.declared(...options.axes.flatMap((axis) => AXES[axis])).map((decl) => [decl, tracks] as const),
        )
            .filter(([decl]) => !Option.exists(Selector.owner(decl), (rule) => options.ignoreSelectors(rule.selector) || options.ignoreSelectors(Selector.of(rule).canonical)))
            .flatMap(([decl, inspect]) => inspect(Value.of(decl), Value.of(decl).nodes));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { gridMinmax };
