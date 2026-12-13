import { root } from 'postcss';
import type { Config } from 'stylelint';
import { manifest } from '#/manifest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const themeReference = (file: string, render: (file: string) => Promise<string>): Extract<NonNullable<Config['referenceFiles']>, { readonly files: unknown }> => ({
    files: file,
    customSyntax: { parse: () => root() },
    loader: {
        postcssPlugin: `${manifest.namespace}-theme-loader`,
        Once: (ast, { postcss }) =>
            render(file).then((css) => {
                ast.append(postcss.parse(css, { from: file }).nodes);
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
