import { type ComponentValue, type FunctionNode, isFunctionNode, isSimpleBlockNode, isTokenNode, type TokenNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent } from '@csstools/css-tokenizer';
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
        const isRawToken = (node: TokenNode, source: string): boolean => {
            const { start, end } = Value.span(node);
            const nativeGap = ignoreColorSyntaxes === undefined && (node.value[1].includes('\\') || BLOCK_DELIMITER.test(`${source[start - 1] ?? ''}${source[end] ?? ''}`));
            const literal = colors && Option.exists(Option.map(Value.color(node), Value.colorKind), (kind) => kind !== 'keyword' && (!ignored.has(kind) || nativeGap));
            return literal || other.some((type) => (type !== EASING || !isTokenIdent(node.value)) && Value.matches(lexer, type, [node]));
        };
        const isRawCall = (fn: FunctionNode): boolean => {
            const kind = colors ? Option.map(Value.color(fn), Value.colorKind) : Option.none<Kind>();
            const colorCall = colors && colorFunctions.has(`${Value.callee(fn) ?? ''}()`);
            const relative = Option.contains(kind, 'relative') || (colorCall && Option.contains(Value.ident(Value.significant(fn.value)[0]), 'from'));
            return Option.contains(kind, 'literal') || (relative ? !allowRelativeColors : colorCall && Value.matches(lexer, 'color-function', [fn])) || other.some((type) => Value.matches(lexer, type, [fn]));
        };
        const literals = (nodes: readonly ComponentValue[], source: string): readonly ComponentValue[] =>
            nodes.flatMap((node) => {
                const name = Value.callee(node) ?? '';
                const alternatives = isFunctionNode(node) ? (OPAQUE[name]?.(node) ?? (isRawCall(node) ? undefined : [node.value])) : isSimpleBlockNode(node) ? [node.value] : [];
                return alternatives === undefined || (isTokenNode(node) && isRawToken(node, source)) ? [node] : alternatives.flatMap((parts) => literals(parts, source));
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
