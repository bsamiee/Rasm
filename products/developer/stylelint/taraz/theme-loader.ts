import { andThen, promise, runPromise, sync } from 'effect/Effect';
import { root } from 'postcss';
import type { Config } from 'stylelint';
import { manifest } from '#/manifest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const themeReference = (file: string, render: (file: string) => Promise<string>): Extract<NonNullable<Config['referenceFiles']>, { readonly files: unknown }> => ({
    files: file,
    customSyntax: { parse: () => root() },
    loader: {
        postcssPlugin: `${manifest.namespace}-theme-loader`,
        Once: (ast, { parse, result }) => {
            const from = result.opts.from ?? file;
            return promise(() => render(from)).pipe(
                andThen((css) =>
                    sync(() => {
                        ast.append(parse(css, { from }));
                    }),
                ),
                runPromise,
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
