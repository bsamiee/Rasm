import { isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { parseDashedFunctionArguments } from '@csstools/custom-function-parser';
import { Array, Number, Option, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SKIP_FUNCTIONS = new Set(['url', 'attr']);
const DASHED_FN_CALL = /--[a-z0-9_-]+\(/iu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUnknownFunctions = defineRule({
    name: 'rasm/no-unknown-functions',
    messages: {
        unknown: (name: string) => `Unexpected unknown custom function "${name}()"`,
        invalidArity: (name: string, actual: number, expected: string) => `Custom function "${name}()" expects ${expected} argument(s), received ${actual}`,
        invalidArgs: (name: string) => `Custom function "${name}()" has malformed arguments`,
    },
    meta: { url: 'https://drafts.csswg.org/css-mixins-1/#function-rule' },
    primary: Schema.Literal(true),
    secondary: {
        ignoreFunctions: Values.PatternSchema.pipe(Schema.Array, Schema.optionalKey),
    },
    prepare: (_primary, secondary) => ({
        ignoreFunction: Values.compileMatcher(secondary.ignoreFunctions ?? []),
    }),
    check: ({ root, result, config }) => {
        const resolved = Sheet.resolve(root, result.stylelint.referenceRoots);
        return Sheet.index(root)
            .declarations.filter((decl) => DASHED_FN_CALL.test(decl.value))
            .flatMap((declaration) => {
                const offset = Values.declarationOffset(declaration);
                const calls = Values.collect<{ readonly name: string; readonly argCount: Option.Option<number>; readonly start: number; readonly end: number }>(Values.parseDecl(declaration), (node) =>
                    Values.matchNode(node, {
                        onFunction: (fn) => {
                            const name = fn.getName();
                            const parsedArgs = name.startsWith('--') && fn.value.some((item) => !isWhiteSpaceOrCommentNode(item)) ? parseDashedFunctionArguments([...fn.value]) : [];
                            const argCount = parsedArgs === false ? Option.none<number>() : Option.some(parsedArgs.length);
                            const dashedResult = name.startsWith('--') ? { emit: [{ name, argCount, ...Values.span(fn) }], recurse: true } : {};
                            return SKIP_FUNCTIONS.has(name.toLowerCase()) ? { recurse: false } : dashedResult;
                        },
                        onOther: () => ({}),
                    }),
                );
                return calls
                    .filter((call) => !config.ignoreFunction(call.name))
                    .flatMap((call) => {
                        const span = { start: offset + call.start, end: offset + call.end };
                        return resolved.getFunction(call.name).pipe(
                            Option.match({
                                onNone: () => ({ node: declaration, message: 'unknown' as const, args: [call.name] as const, span }),
                                onSome: (signature) =>
                                    Option.match(call.argCount, {
                                        onNone: () => ({ node: declaration, message: 'invalidArgs' as const, args: [call.name] as const, span }),
                                        onSome: (actual) => {
                                            const expected = signature.minArgs === signature.maxArgs ? `${signature.minArgs}` : `${signature.minArgs}..${signature.maxArgs}`;
                                            return Number.between(actual, { minimum: signature.minArgs, maximum: signature.maxArgs }) ? undefined : { node: declaration, message: 'invalidArity' as const, args: [call.name, actual, expected] as const, span };
                                        },
                                    }),
                            }),
                            Array.fromNullishOr,
                        );
                    });
            });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUnknownFunctions };
