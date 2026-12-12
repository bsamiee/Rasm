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
} => {
    const rendered = new Map<string, Promise<string>>();
    const parsed = new Map<string, Root>();
    return {
        files: file,
        customSyntax: { parse: () => root() },
        loader: {
            postcssPlugin: 'rasm-theme-loader',
            Once: (ast, { postcss }) =>
                Effect.runPromise(
                    Effect.promise(() => rendered.getOrInsertComputed(file, render)).pipe(
                        Effect.andThen((css) =>
                            Effect.sync(() => {
                                const cached = parsed.getOrInsertComputed(file, () => postcss.parse(css, { from: file }));
                                ast.removeAll();
                                ast.append(cached.nodes.map((node) => node.clone()));
                            }),
                        ),
                    ),
                ),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
