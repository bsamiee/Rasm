import { color, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent } from '@csstools/css-tokenizer';
import { Array, Match, Option, Schema } from 'effect';
import { AtRule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [TYPES] ---------------------------------------------------------------------------

type SearchOptions = {
    readonly allowRelativeColors: boolean;
    readonly ignoreHex: boolean;
    readonly ignoreNamed: boolean;
    readonly isColorCall: (text: string) => boolean;
    readonly isEasingCall: (text: string) => boolean;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const SKIP_FUNCTIONS = new Set(['url', 'attr']);
const EASING_FUNCTIONS = new Set(['cubic-bezier', 'linear', 'steps']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const findRawLiterals = (nodes: readonly ComponentValue[], options: SearchOptions): readonly { readonly text: string; readonly start: number; readonly end: number }[] =>
    nodes.flatMap((node) =>
        Values.matchNode(node, {
            onFunction: (fn) => {
                const name = fn.getName().toLowerCase();
                return Match.value(name).pipe(
                    Match.when(
                        (key) => SKIP_FUNCTIONS.has(key),
                        () => [],
                    ),
                    Match.when('if', () => Values.ifClauses(fn).flatMap(({ value }) => findRawLiterals(value, options))),
                    Match.when('var', () =>
                        Values.args(fn)
                            .slice(1)
                            .flatMap((fallback) => findRawLiterals(fallback, options)),
                    ),
                    Match.when('light-dark', () => findRawLiterals(fn.value, options)),
                    Match.orElse(() => {
                        const parsedColor = color(fn);
                        const isCombinator = parsedColor !== false && (parsedColor.syntaxFlags.has(SyntaxFlag.ColorMix) || parsedColor.syntaxFlags.has(SyntaxFlag.ColorMixVariadic) || parsedColor.syntaxFlags.has(SyntaxFlag.ContrastColor));
                        const hasFromOrigin = parsedColor === false && Array.findFirst(fn.value, (item) => (isWhiteSpaceOrCommentNode(item) ? Option.none() : Option.some(item))).pipe(Option.exists((item) => isTokenNode(item) && isTokenIdent(item.value) && /^from$/iu.test(item.value[4].value)));
                        const isRelative = parsedColor === false ? hasFromOrigin && !name.includes('gradient') : parsedColor.syntaxFlags.has(SyntaxFlag.RelativeColorSyntax) || parsedColor.syntaxFlags.has(SyntaxFlag.RelativeAlphaSyntax);
                        const isFallbackLiteral = parsedColor === false && !isRelative && (EASING_FUNCTIONS.has(name) || options.isEasingCall(fn.toString()) || (name !== 'color-mix' && name !== 'contrast-color' && options.isColorCall(fn.toString())));
                        const emitLiteral = parsedColor === false ? (isRelative && !options.allowRelativeColors) || isFallbackLiteral : !isCombinator && (!isRelative || !options.allowRelativeColors);
                        return emitLiteral ? [{ text: fn.toString(), ...Values.span(fn) }] : findRawLiterals(fn.value, options);
                    }),
                );
            },
            onBlock: (block) => findRawLiterals(block.value, options),
            onToken: (token) => {
                const parsedColor = color(token);
                const rejected = parsedColor !== false && !(parsedColor.syntaxFlags.has(SyntaxFlag.ColorKeyword) && !parsedColor.syntaxFlags.has(SyntaxFlag.NamedColor)) && !(parsedColor.syntaxFlags.has(SyntaxFlag.Hex) && options.ignoreHex) && !(parsedColor.syntaxFlags.has(SyntaxFlag.NamedColor) && options.ignoreNamed);
                return rejected ? [{ text: token.toString(), ...Values.span(token) }] : [];
            },
            onOther: () => [],
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRawTokenLiterals = defineRule({
    name: 'rasm/no-raw-token-literals',
    messages: {
        rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in custom property "${prop}" outside token layers`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/Using_CSS_custom_properties' },
    primary: Schema.Literal(true),
    secondary: {
        tokenLayers: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        allowRelativeColors: Schema.optionalKey(Schema.Boolean),
        ignoreColorSyntaxes: Schema.Literals(['hex', 'named']).pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => {
        const ignored = new Set(secondary.ignoreColorSyntaxes);
        return {
            tokenLayers: new Set((secondary.tokenLayers ?? ['tokens']).map((layer) => layer.toLowerCase())),
            allowRelativeColors: secondary.allowRelativeColors ?? true,
            ignoreHex: ignored.has('hex'),
            ignoreNamed: ignored.has('named'),
        };
    },
    check: ({ root, result, config }) => {
        const lexer = Values.lexer(result);
        const searchOptions: SearchOptions = {
            allowRelativeColors: config.allowRelativeColors,
            ignoreHex: config.ignoreHex,
            ignoreNamed: config.ignoreNamed,
            isColorCall: (text) => Option.exists(lexer, (entry) => entry.matchType('color', text).error === null),
            isEasingCall: (text) => Option.exists(lexer, (entry) => entry.matchType('easing-function', text).error === null),
        };
        return Sheet.index(root)
            .declarations.filter((decl) => decl.prop.startsWith('--') && !Sheet.isWithinLayer(decl, config.tokenLayers) && !(decl.parent instanceof AtRule && /^property$/iu.test(decl.parent.name)))
            .flatMap((declaration) => {
                const offset = Values.declarationOffset(declaration);
                return findRawLiterals(Values.parseDecl(declaration), searchOptions).map((literal) => ({
                    node: declaration,
                    message: 'rejected' as const,
                    args: [literal.text, declaration.prop] as const,
                    span: { start: offset + literal.start, end: offset + literal.end },
                }));
            });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRawTokenLiterals };
