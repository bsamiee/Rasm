import { Effect, UndefinedOr } from 'effect';
import { Input, root } from 'postcss';
import type { Config } from 'stylelint';
import { manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Reference = Extract<Config['referenceFiles'], { readonly files: unknown }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const themeReference = (files: Reference['files'], render: (file: string, source: string) => string | Promise<string>): Reference => ({
    files,
    customSyntax: { parse: (source, options) => root({ source: { input: new Input('', { ...options, document: String(source) }) } }) },
    loader: {
        postcssPlugin: `${manifest.namespace}-theme-reference`,
        Once: (ast, { parse }) => {
            const { from, document } = UndefinedOr.getOrThrow(ast.source).input;
            return Effect.promise(() => Promise.resolve(render(from, document))).pipe(
                Effect.map((rendered) => ast.append(parse(rendered, { from }))),
                Effect.asVoid,
                Effect.runPromise,
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
