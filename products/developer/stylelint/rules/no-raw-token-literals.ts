import { color, SyntaxFlag } from '@csstools/css-color-parser';
import { type ComponentValue, type FunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent } from '@csstools/css-tokenizer';
import { Option, type Record, Schema, UndefinedOr } from 'effect';
import { AtRule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EASING_FUNCTIONS = new Set(['cubic-bezier', 'linear', 'steps']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const FN_HANDLERS: Record.ReadonlyRecord<string, (fn: FunctionNode, options: { readonly allowRelativeColors: boolean; readonly ignoreHex: boolean; readonly ignoreNamed: boolean }, lexer: ReturnType<typeof Values.lexer>) => readonly { readonly text: string; readonly start: number; readonly end: number }[]> = {
    url: () => [],
    attr: () => [],
    if: (fn, options, lexer) => Values.ifClauses(fn).flatMap(({ value }) => findRawLiterals(value, options, lexer)),
    var: (fn, options, lexer) => Values.args(fn).flatMap((fallback, index) => (index > 0 ? findRawLiterals(fallback, options, lexer) : [])),
    'light-dark': (fn, options, lexer) => findRawLiterals(fn.value, options, lexer),
};

const findRawLiterals = (nodes: readonly ComponentValue[], options: { readonly allowRelativeColors: boolean; readonly ignoreHex: boolean; readonly ignoreNamed: boolean }, lexer: ReturnType<typeof Values.lexer>): readonly { readonly text: string; readonly start: number; readonly end: number }[] =>
    nodes.flatMap((node) =>
        Values.matchNode(node, {
            onFunction: (fn) => {
                const name = fn.getName().toLowerCase();
                return UndefinedOr.match(FN_HANDLERS[name], {
                    onDefined: (handle) => handle(fn, options, lexer),
                    onUndefined: () => {
                        const parsedColor = color(fn);
                        const isCombinator = parsedColor !== false && (parsedColor.syntaxFlags.has(SyntaxFlag.ColorMix) || parsedColor.syntaxFlags.has(SyntaxFlag.ColorMixVariadic) || parsedColor.syntaxFlags.has(SyntaxFlag.ContrastColor));
                        const firstNonWs = fn.value.find((item) => !isWhiteSpaceOrCommentNode(item));
                        const hasFromOrigin = parsedColor === false && firstNonWs !== undefined && isTokenNode(firstNonWs) && isTokenIdent(firstNonWs.value) && firstNonWs.value[4].value.toLowerCase() === 'from';
                        const isRelative = parsedColor === false ? hasFromOrigin && !name.includes('gradient') : parsedColor.syntaxFlags.has(SyntaxFlag.RelativeColorSyntax) || parsedColor.syntaxFlags.has(SyntaxFlag.RelativeAlphaSyntax);
                        const matchesType = (type: string) => Option.exists(lexer, (entry) => entry.matchType(type, fn.toString()).error === null);
                        const isFallbackLiteral = parsedColor === false && !isRelative && (EASING_FUNCTIONS.has(name) || matchesType('easing-function') || (name !== 'color-mix' && name !== 'contrast-color' && matchesType('color')));
                        const emitLiteral = parsedColor === false ? (isRelative && !options.allowRelativeColors) || isFallbackLiteral : !isCombinator && (!isRelative || !options.allowRelativeColors);
                        return emitLiteral ? [{ text: fn.toString(), ...Values.span(fn) }] : findRawLiterals(fn.value, options, lexer);
                    },
                });
            },
            onBlock: (block) => findRawLiterals(block.value, options, lexer),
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
    messages: { rejected: (literal: string, prop: string) => `Unexpected raw token literal "${literal}" in custom property "${prop}" outside token layers` },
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
        return Sheet.index(root)
            .declarations.filter((decl) => decl.prop.startsWith('--') && !Sheet.isWithinLayer(decl, config.tokenLayers) && !(decl.parent instanceof AtRule && decl.parent.name.toLowerCase() === 'property'))
            .flatMap((declaration) => {
                const offset = Values.declarationOffset(declaration);
                return findRawLiterals(Values.parseDecl(declaration), config, lexer).map((literal) => ({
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
