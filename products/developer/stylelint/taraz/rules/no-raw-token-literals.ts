import type { ComponentValue } from '@csstools/css-parser-algorithms';
import { isTokenNumeric } from '@csstools/css-tokenizer';
import { Effect, Match, Option, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = ReturnType<typeof Value.colorKind>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE_RULE = 'value-type-custom-property-required-list';
const COLOR = 'color';
const SUBSTITUTIONS = new Set(['attr', 'env', 'var']);

// --- [MODELS] --------------------------------------------------------------------------

const decodeCore = Schema.decodeUnknownOption(Schema.Struct({ rules: Schema.Struct({ [CORE_RULE]: Schema.TupleWithRest(Schema.Tuple([Schema.ArrayEnsure(Schema.String)]), [Schema.Unknown]) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRawTokenLiterals = LintRule.make(import.meta.url, {
    messages: { rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in custom property "${prop}" outside token layers` },
    options: {
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
        types: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([COLOR, 'easing-function']))),
        allowRelativeColors: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
        ignoreColorSyntaxes: Schema.Literals(['hex', 'named']).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['hex', 'named'] as const))),
    },
    check: ({ result, sheet, options: { tokenLayers, types: configured, allowRelativeColors, ignoreColorSyntaxes } }) => {
        const layers = new Set(tokenLayers.map((layer) => layer.toLowerCase()));
        const types = Option.match(decodeCore(result.stylelint.config), { onNone: () => configured, onSome: ({ rules }) => rules[CORE_RULE][0] });
        const colors = types.includes(COLOR);
        const other = types.filter((type) => type !== COLOR);
        const grammar = Option.map(Value.lexer(result), (lexer) => lexer.getType('color-function')?.syntax);
        const colorFunctions = new Set(Option.toArray(grammar).flatMap((node) => (node?.type === 'Group' ? node.terms.flatMap((term) => (term.type === 'Type' ? [term.name] : [])) : [])));
        const ignored = new Set<Kind>(['keyword', ...ignoreColorSyntaxes]);
        const literals = (nodes: readonly ComponentValue[]): readonly ComponentValue[] =>
            nodes.flatMap((node) =>
                Value.match<readonly ComponentValue[]>(node, {
                    onOther: () => [],
                    onBlock: ({ value }) => literals(value),
                    onToken: ({ value }) => ((colors && Option.exists(Value.color(node), (data) => !ignored.has(Value.colorKind(data)))) || (isTokenNumeric(value) && other.some((type) => Value.matches(result, type, [node]))) ? [node] : []),
                    onFunction: (fn) =>
                        Match.value(fn.getName().toLowerCase()).pipe(
                            Match.when('url', () => []),
                            Match.when('if', () => Value.branches(fn).flatMap(({ value }) => literals(value))),
                            Match.when(
                                (name) => SUBSTITUTIONS.has(name),
                                () => Value.args(fn).slice(1).flatMap(literals),
                            ),
                            Match.orElse((name) => {
                                const kind = colors ? Option.map(Value.color(fn), Value.colorKind) : Option.none<Kind>();
                                const colorCall = colors && colorFunctions.has(`${name}()`);
                                const relative =
                                    Option.contains(kind, 'relative') ||
                                    (colorCall &&
                                        Value.significant(fn.value)
                                            .slice(0, 1)
                                            .some((part) => Option.contains(Value.ident(part), 'from')));
                                const raw = Option.contains(kind, 'literal') || (colorCall && !relative && Value.matches(result, 'color-function', [fn]));
                                return raw || (relative && !allowRelativeColors) || other.some((type) => Value.matches(result, type, [fn])) ? [fn] : literals(fn.value);
                            }),
                        ),
                }),
            );
        return sheet.declarations
            .filter((decl) => Option.isSome(Sheet.customProperty(decl)) && !Sheet.isWithinLayer(decl, layers))
            .flatMap((decl) => literals(Value.of(decl)).map((node) => ({ node: decl, message: 'rejected' as const, args: [node.toString(), decl.prop] as const, span: Value.at(decl, Value.span(node)) })));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRawTokenLiterals };
