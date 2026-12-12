import { type Plugin, type Root, root } from 'postcss';

// --- [OPERATIONS] ----------------------------------------------------------------------

const applyNodes = (ast: Root, cached: Root): void => {
    ast.removeAll();
    ast.append(cached.nodes.map((node) => node.clone()));
};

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
                rendered
                    .getOrInsertComputed(file, (target) =>
                        Promise.try(render, target).catch((error: unknown) => {
                            rendered.delete(target);
                            throw error;
                        }),
                    )
                    .then((css) =>
                        applyNodes(
                            ast,
                            parsed.getOrInsertComputed(file, () => postcss.parse(css, { from: file })),
                        ),
                    ),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { themeReference };
