import { type ComponentValue, type FunctionNode, isFunctionNode, type TokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumeric } from '@csstools/css-tokenizer';
import { Array, Data, Effect, Option, pipe, type Record, Schema } from 'effect';
import type { PostcssResult } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = ReturnType<typeof Value.colorKind>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE_RULE = 'value-type-custom-property-required-list';
const COLOR = 'color';
const GRADIENT = /gradient$/iu;
const PARTS: Record.ReadonlyRecord<string, (fn: FunctionNode) => readonly (readonly ComponentValue[])[]> = {
    url: () => [],
    attr: () => [],
    var: (fn) => Value.args(fn).slice(1),
    if: (fn) => Value.branches(fn).map(({ value }) => value),
};

// --- [MODELS] --------------------------------------------------------------------------

const decodeCore = Schema.decodeUnknownOption(Schema.Struct({ rules: Schema.Struct({ [CORE_RULE]: Schema.TupleWithRest(Schema.Tuple([Schema.ArrayEnsure(Schema.String)]), [Schema.Unknown]) }) }));

class Literals extends Data.Class<{ readonly result: PostcssResult; readonly colors: boolean; readonly types: readonly string[]; readonly allowRelativeColors: boolean; readonly ignored: ReadonlySet<Kind> }> {
    of(nodes: readonly ComponentValue[]): readonly ComponentValue[] {
        return nodes.flatMap((node) =>
            Value.match<readonly ComponentValue[]>(node, {
                onFunction: (fn) => PARTS[fn.getName().toLowerCase()]?.(fn).flatMap((part) => this.of(part)) ?? OUTCOMES[this.verdict(fn)](fn, this),
                onBlock: (block) => this.of(block.value),
                onToken: (token) => OUTCOMES[this.verdict(token)](token, this),
                onOther: Array.empty,
            }),
        );
    }

    verdict(node: FunctionNode | TokenNode): keyof typeof OUTCOMES {
        return (
            this.colors
                ? Value.color(node).pipe(
                      Option.map(Value.colorKind),
                      Option.orElse(() =>
                          Option.liftPredicate(node, isFunctionNode).pipe(
                              Option.filter((fn) => !GRADIENT.test(fn.getName())),
                              Option.flatMap((fn) => Array.head(Value.significant(fn.value))),
                              Option.flatMap(Value.ident),
                              Option.filter((name) => name === 'from'),
                              Option.as<Kind>('relative'),
                          ),
                      ),
                  )
                : Option.none<Kind>()
        ).pipe(
            Option.map((found): keyof typeof OUTCOMES => (this.ignored.has(found) ? 'allow' : VERDICTS[found](this))),
            Option.getOrElse((): keyof typeof OUTCOMES => ((isFunctionNode(node) || isTokenNumeric(node.value)) && this.types.some((type) => Value.matches(this.result, type, [node])) ? 'report' : 'descend')),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const OUTCOMES = {
    report: (node) => [node],
    descend: (node, literals) => (isFunctionNode(node) ? literals.of(node.value) : []),
    allow: () => [],
} satisfies Record.ReadonlyRecord<string, (node: FunctionNode | TokenNode, literals: Literals) => readonly ComponentValue[]>;

const VERDICTS: Record.ReadonlyRecord<Kind, (literals: Literals) => keyof typeof OUTCOMES> = {
    combinator: () => 'descend',
    relative: ({ allowRelativeColors }) => (allowRelativeColors ? 'descend' : 'report'),
    hex: () => 'report',
    named: () => 'report',
    keyword: () => 'allow',
    literal: () => 'report',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRawTokenLiterals = LintRule.make({
    name: 'no-raw-token-literals',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/Using_CSS_custom_properties',
    messages: { rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in custom property "${prop}" outside token layers` },
    options: {
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['tokens']))),
        types: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([COLOR, 'easing-function']))),
        allowRelativeColors: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))),
        ignoreColorSyntaxes: Schema.Literals(['hex', 'named']).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed(['hex', 'named'] as const))),
    },
    compile: ({ tokenLayers, types, allowRelativeColors, ignoreColorSyntaxes }) => ({ layers: new Set(tokenLayers.map((layer) => layer.toLowerCase())), types, allowRelativeColors, ignored: new Set<Kind>(ignoreColorSyntaxes) }),
    check: ({ result, sheet, options }) =>
        pipe(
            decodeCore(result.stylelint.config),
            Option.map(({ rules }) => rules[CORE_RULE][0]),
            Option.getOrElse(() => options.types),
            (types) => new Literals({ result, colors: types.includes(COLOR), types: types.filter((type) => type !== COLOR), allowRelativeColors: options.allowRelativeColors, ignored: options.ignored }),
            (literals) =>
                sheet.declarations.filter((decl) => decl.prop.startsWith('--') && !Sheet.isWithinLayer(decl, options.layers)).flatMap((decl) => literals.of(Value.of(decl)).map((node) => ({ node: decl, message: 'rejected' as const, args: [node.toString(), decl.prop] as const, span: Value.at(decl, Value.span(node)) }))),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRawTokenLiterals };
