import { Effect } from 'effect';
import { type Plugin, type Root, root } from 'postcss';

// --- [OPERATIONS] ----------------------------------------------------------------------

const themeReference = (
    file: string,
    render: (file: string) => Promise<string>,
): {
    readonly files: string;
    readonly customSyntax: { readonly parse: () => Root };
    readonly loader: Plugin;
} => ({
    files: file,
    customSyntax: { parse: () => root() },
    loader: {
        postcssPlugin: 'rasm-theme-loader',
        Once: (ast, { postcss }) =>
            Effect.runPromise(
                Effect.promise(() => render(file)).pipe(
                    Effect.andThen((css) =>
                        Effect.sync(() => {
                            ast.removeAll();
                            ast.append(postcss.parse(css, { from: file }).nodes);
                        }),
                    ),
                ),
            ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
