import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { Effect, Option, type Record, Schema, Struct } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = ReturnType<typeof Value.colorKind>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE_RULE = 'value-type-custom-property-required-list';
const COLOR = 'color';
const EASING = 'easing-function';
const NATIVE = { hex: ['color-no-hex', true], named: ['color-named', 'never'] } as const;
const BLOCK_DELIMITER = /[[\]{}]/u;
const fallbacks = (fn: FunctionNode): readonly (readonly ComponentValue[])[] => Value.args(fn).slice(1);
const OPAQUE: Record.ReadonlyRecord<string, (fn: FunctionNode) => readonly (readonly ComponentValue[])[]> = { attr: fallbacks, env: fallbacks, if: (fn) => Value.branches(fn).map(({ value }) => value), url: () => [], var: fallbacks };

// --- [MODELS] --------------------------------------------------------------------------

const decodeCore = Schema.decodeUnknownOption(Schema.Struct({ rules: Schema.Struct({ [CORE_RULE]: Schema.TupleWithRest(Schema.Tuple([Schema.ArrayEnsure(Schema.String)]), [Schema.Unknown]) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRawTokenLiterals = LintRule.make(import.meta.url, {
    messages: { rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in custom property "${prop}" outside token layers` },
    options: {
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
        types: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([COLOR, EASING]))),
        allowRelativeColors: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
        ignoreColorSyntaxes: Schema.Literals(Struct.keys(NATIVE)).pipe(Schema.Array, Schema.optionalKey),
    },
    check: ({ result, sheet, lexer, options: { tokenLayers, types: configured, allowRelativeColors, ignoreColorSyntaxes }, found }) => {
        const layers = new Set(tokenLayers.map((layer) => layer.toLowerCase()));
        const types = Option.match(decodeCore(result.stylelint.config), { onNone: () => configured, onSome: ({ rules }) => rules[CORE_RULE][0] });
        const colors = types.includes(COLOR);
        const other = types.filter((type) => type !== COLOR);
        const grammar = lexer.getType('color-function')?.syntax;
        const colorFunctions = new Set(grammar?.type === 'Group' ? grammar.terms.flatMap((term) => (term.type === 'Type' ? [term.name] : [])) : []);
        const ignored = new Set<Kind>(
            ignoreColorSyntaxes ??
                Struct.keys(NATIVE).filter((kind) => {
                    const [rule, enabled] = NATIVE[kind];
                    const setting: unknown = result.stylelint.config?.rules?.[rule];
                    return Array.isArray(setting) && setting.length === 1 && setting[0] === enabled;
                }),
        );
        const literals = (nodes: readonly ComponentValue[], source: string): readonly ComponentValue[] =>
            nodes.flatMap((node) => {
                const name = Value.callee(node) ?? '';
                const { start, end } = Value.span(node);
                const kind = colors && !isSimpleBlockNode(node) ? Value.color(node).pipe(Option.map(Value.colorKind)) : Option.none<Kind>();
                const typed = other.some((type) => (type !== EASING || Option.isNone(Value.ident(node))) && Value.matches(lexer, type, [node]));
                const nativeGap = ignoreColorSyntaxes === undefined && (node.toString().includes('\\') || BLOCK_DELIMITER.test(`${source[start - 1] ?? ''}${source[end] ?? ''}`));
                const isRawToken = isTokenNode(node) && (typed || Option.exists(kind, (color) => color !== 'keyword' && (!ignored.has(color) || nativeGap)));
                const colorCall = colors && colorFunctions.has(`${name}()`);
                const relative = Option.contains(kind, 'relative') || (colorCall && isFunctionNode(node) && Option.contains(Value.ident(Value.significant(node.value)[0]), 'from'));
                const isRawCall = isFunctionNode(node) && OPAQUE[name] === undefined && (typed || Option.contains(kind, 'literal') || (relative ? !allowRelativeColors : colorCall && Value.matches(lexer, 'color-function', [node])));
                const inner = isFunctionNode(node) || isSimpleBlockNode(node) ? [node.value] : [];
                return isRawToken || isRawCall ? [node] : ((isFunctionNode(node) ? OPAQUE[name]?.(node) : undefined) ?? inner).flatMap((parts) => literals(parts, source));
            });
        return sheet.customProperties
            .filter((decl) => !Sheet.isWithinLayer(decl, layers))
            .flatMap((decl) => {
                const value = Value.of(decl);
                return literals(value.nodes, value.source).map((node) => found('rejected', value.at(Value.span(node)), node.toString(), decl.prop));
            });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRawTokenLiterals };
