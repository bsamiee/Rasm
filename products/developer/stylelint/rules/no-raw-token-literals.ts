import { type ComponentValue, type FunctionNode, isFunctionNode, type TokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumeric } from '@csstools/css-tokenizer';
import { Array, Effect, Option, type Record, Schema } from 'effect';
import type { PostcssResult } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = ReturnType<typeof Value.colorKind>;
type Verdict = 'report' | 'descend' | 'allow';
type Scope = { readonly result: PostcssResult; readonly colors: boolean; readonly types: readonly string[]; readonly allowRelativeColors: boolean; readonly ignored: ReadonlySet<string> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE_RULE = 'value-type-custom-property-required-list';
const COLOR = 'color';
const ORIGIN = 'from';
const GRADIENT = /gradient$/iu;
const PARTS: Record.ReadonlyRecord<string, (fn: FunctionNode) => readonly (readonly ComponentValue[])[]> = {
    url: () => [],
    attr: () => [],
    var: (fn) => Value.args(fn).slice(1),
    if: (fn) => Value.branches(fn).map(({ value }) => value),
};
const VERDICTS: { readonly [K in Kind]: (scope: Scope) => Verdict } = {
    combinator: () => 'descend',
    relative: ({ allowRelativeColors }) => (allowRelativeColors ? 'descend' : 'report'),
    hex: () => 'report',
    named: () => 'report',
    keyword: () => 'allow',
    literal: () => 'report',
};

// --- [MODELS] --------------------------------------------------------------------------

const decodeCore = Schema.decodeUnknownOption(Schema.Struct({ rules: Schema.Struct({ [CORE_RULE]: Schema.TupleWithRest(Schema.Tuple([Schema.ArrayEnsure(Schema.String)]), [Schema.Unknown]) }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const kind = (node: FunctionNode | TokenNode): Option.Option<Kind> =>
    Value.color(node).pipe(
        Option.map(Value.colorKind),
        Option.orElse(() =>
            isFunctionNode(node) &&
            !GRADIENT.test(node.getName()) &&
            Array.head(Value.significant(node.value)).pipe(
                Option.flatMap(Value.ident),
                Option.exists((name) => name === ORIGIN),
            )
                ? Option.some('relative' as const)
                : Option.none(),
        ),
    );

const verdict = (node: FunctionNode | TokenNode, scope: Scope): Verdict =>
    (scope.colors ? kind(node) : Option.none()).pipe(
        Option.map((found): Verdict => (scope.ignored.has(found) ? 'allow' : VERDICTS[found](scope))),
        Option.getOrElse((): Verdict => ((isFunctionNode(node) || isTokenNumeric(node.value)) && scope.types.some((type) => Value.matches(scope.result, type, [node])) ? 'report' : 'descend')),
    );

const literals = (nodes: readonly ComponentValue[], scope: Scope): readonly ComponentValue[] =>
    nodes.flatMap((node) =>
        Value.match<readonly ComponentValue[]>(node, {
            onFunction: (fn) => PARTS[fn.getName().toLowerCase()]?.(fn).flatMap((part) => literals(part, scope)) ?? OUTCOMES[verdict(fn, scope)](fn, scope),
            onBlock: (block) => literals(block.value, scope),
            onToken: (token) => OUTCOMES[verdict(token, scope)](token, scope),
            onOther: Array.empty,
        }),
    );

const OUTCOMES: { readonly [K in Verdict]: (node: FunctionNode | TokenNode, scope: Scope) => readonly ComponentValue[] } = {
    report: (node) => [node],
    descend: (node, scope) => (isFunctionNode(node) ? literals(node.value, scope) : []),
    allow: () => [],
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
    compile: ({ tokenLayers, types, allowRelativeColors, ignoreColorSyntaxes }) => ({ layers: new Set(tokenLayers.map((layer) => layer.toLowerCase())), types, allowRelativeColors, ignored: new Set<string>(ignoreColorSyntaxes) }),
    check: ({ result, sheet, options }) => {
        const types = decodeCore(result.stylelint.config).pipe(
            Option.map(({ rules }) => rules[CORE_RULE][0]),
            Option.getOrElse(() => options.types),
        );
        const scope = { result, colors: types.includes(COLOR), types: types.filter((type) => type !== COLOR), allowRelativeColors: options.allowRelativeColors, ignored: options.ignored };
        return sheet.declarations
            .filter((decl) => decl.prop.startsWith('--') && !Sheet.isWithinLayer(decl, options.layers))
            .flatMap((decl) => literals(Value.of(decl), scope).map((node) => ({ node: decl, message: 'rejected' as const, args: [node.toString(), decl.prop] as const, span: Value.at(decl, Value.span(node)) })));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRawTokenLiterals };
