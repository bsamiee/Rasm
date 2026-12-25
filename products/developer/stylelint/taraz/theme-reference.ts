import { Effect } from 'effect';
import { root } from 'postcss';
import type { Config } from 'stylelint';
import { manifest } from '#/manifest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const themeReference = (file: string, render: (file: string) => Promise<string>): Extract<NonNullable<Config['referenceFiles']>, { readonly files: unknown }> => ({
    files: file,
    customSyntax: { parse: () => root() },
    loader: {
        postcssPlugin: `${manifest.namespace}-theme-reference`,
        Once: (ast, { parse, result }) => {
            const from = result.opts.from ?? file;
            return Effect.promise(() => render(from)).pipe(
                Effect.map((css) => ast.append(parse(css, { from }))),
                Effect.asVoid,
                Effect.runPromise,
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
