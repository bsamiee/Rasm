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
            return render(from).then((css) => {
                ast.append(parse(css, { from }));
                return undefined;
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
