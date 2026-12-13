import { root } from 'postcss';
import type { Config } from 'stylelint';

// --- [OPERATIONS] ----------------------------------------------------------------------

const themeReference = (file: string, render: (file: string) => Promise<string>): Extract<NonNullable<Config['referenceFiles']>, { readonly files: unknown }> => ({
    files: file,
    customSyntax: { parse: () => root() },
    loader: {
        postcssPlugin: 'rasm-theme-loader',
        Once: (ast, { postcss }) =>
            render(file).then((css) => {
                ast.append(postcss.parse(css, { from: file }).nodes);
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
