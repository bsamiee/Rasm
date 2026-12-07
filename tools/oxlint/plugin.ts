import { definePlugin, defineRule, type ESTree } from '@oxlint/plugins';

// --- [TYPES] ---------------------------------------------------------------------------

interface ExportedEntry {
    readonly name: string;
    readonly kind: 'type' | 'value';
    readonly node: ESTree.Node;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALLOWED_STRUCT_CHAINS = new Set(['annotate', 'check', 'mapFields']);
const STRUCT_PRESERVING_PIPE_STEPS = new Set(['annotate', 'brand', 'check', 'encodeKeys', 'mapFields']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPackageJsonSpecifier = (specifier: string) => {
    const bare = specifier.split(/[?#]/u, 1)[0] ?? specifier;
    return bare === 'package.json' || bare.endsWith('/package.json');
};

const collectSchemaBindings = (statements: readonly ESTree.Statement[]) => {
    const valueImports = statements.filter((statement): statement is ESTree.ImportDeclaration => statement.type === 'ImportDeclaration' && statement.importKind !== 'type');
    const namespaces = new Set(
        valueImports.flatMap((declaration) => {
            if (declaration.source.value === 'effect') {
                return declaration.specifiers.flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && specifier.imported.name === 'Schema' ? [specifier.local.name] : []));
            }
            if (declaration.source.value === 'effect/Schema') {
                return declaration.specifiers.flatMap((specifier) => (specifier.type === 'ImportNamespaceSpecifier' ? [specifier.local.name] : []));
            }
            return [];
        }),
    );
    const schemaSpecifiers = valueImports.filter((declaration) => declaration.source.value === 'effect/Schema').flatMap((declaration) => declaration.specifiers);
    const structFns = new Set(schemaSpecifiers.flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && specifier.imported.name === 'Struct' ? [specifier.local.name] : [])));
    const pipeFns = new Set(schemaSpecifiers.flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && STRUCT_PRESERVING_PIPE_STEPS.has(specifier.imported.name) ? [specifier.local.name] : [])));
    return { namespaces, structFns, pipeFns };
};

const isStructPreservingPipeStep = (arg: ESTree.Argument, namespaces: ReadonlySet<string>, pipeFns: ReadonlySet<string>): boolean => {
    if (arg.type !== 'CallExpression') {
        return false;
    }
    if (arg.callee.type === 'Identifier') {
        return pipeFns.has(arg.callee.name);
    }
    return arg.callee.type === 'MemberExpression' && !arg.callee.computed && arg.callee.object.type === 'Identifier' && namespaces.has(arg.callee.object.name) && arg.callee.property.type === 'Identifier' && STRUCT_PRESERVING_PIPE_STEPS.has(arg.callee.property.name);
};

const isPlainStructSchema = (expr: ESTree.Expression, namespaces: ReadonlySet<string>, structFns: ReadonlySet<string>, pipeFns: ReadonlySet<string>): boolean => {
    if (expr.type !== 'CallExpression') {
        return false;
    }
    if (expr.callee.type === 'Identifier') {
        return structFns.has(expr.callee.name);
    }
    if (expr.callee.type !== 'MemberExpression' || expr.callee.computed || expr.callee.property.type !== 'Identifier') {
        return false;
    }
    const method = expr.callee.property.name;
    if (method === 'Struct' && expr.callee.object.type === 'Identifier') {
        return namespaces.has(expr.callee.object.name);
    }
    if (method === 'pipe') {
        return expr.arguments.every((arg) => isStructPreservingPipeStep(arg, namespaces, pipeFns)) && isPlainStructSchema(expr.callee.object, namespaces, structFns, pipeFns);
    }
    return ALLOWED_STRUCT_CHAINS.has(method) ? isPlainStructSchema(expr.callee.object, namespaces, structFns, pipeFns) : false;
};

const moduleVariableDeclarations = (statements: readonly ESTree.Statement[]): readonly ESTree.VariableDeclaration[] =>
    statements.flatMap((statement) => {
        if (statement.type === 'VariableDeclaration') {
            return [statement];
        }
        if (statement.type === 'ExportNamedDeclaration' && statement.declaration?.type === 'VariableDeclaration') {
            return [statement.declaration];
        }
        return [];
    });

const collectModuleStructSchemas = (program: ESTree.Program): ReadonlySet<string> => {
    const { namespaces, structFns, pipeFns } = collectSchemaBindings(program.body);
    if (namespaces.size === 0 && structFns.size === 0) {
        return new Set();
    }
    return new Set(
        moduleVariableDeclarations(program.body)
            .filter((declaration) => declaration.kind === 'const')
            .flatMap((declaration) => declaration.declarations)
            .flatMap((declarator) => (declarator.id.type === 'Identifier' && declarator.init !== null && isPlainStructSchema(declarator.init, namespaces, structFns, pipeFns) ? [declarator.id.name] : [])),
    );
};

const isExecutorCall = (callee: ESTree.Expression): boolean => {
    if (callee.type === 'Identifier') {
        return callee.name === 'executor';
    }
    return callee.type === 'MemberExpression' && !callee.computed && callee.object.type === 'Identifier' && callee.object.name === 'executor' && callee.property.type === 'Identifier' && callee.property.name === 'batch';
};

const collectBindingNames = (pattern: ESTree.BindingPattern | ESTree.BindingRestElement): readonly string[] => {
    if (pattern.type === 'Identifier') {
        return [pattern.name];
    }
    if (pattern.type === 'AssignmentPattern') {
        return collectBindingNames(pattern.left);
    }
    if (pattern.type === 'RestElement') {
        return collectBindingNames(pattern.argument);
    }
    if (pattern.type === 'ArrayPattern') {
        return pattern.elements.flatMap((element) => (element === null ? [] : collectBindingNames(element)));
    }
    return pattern.properties.flatMap((property) => (property.type === 'RestElement' ? collectBindingNames(property.argument) : collectBindingNames(property.value)));
};

const exportedIdentifierName = (node: ESTree.IdentifierName | ESTree.StringLiteral): string => (node.type === 'Identifier' ? node.name : node.value);

const collectExportedEntries = (statements: readonly ESTree.Statement[]): readonly ExportedEntry[] =>
    statements.flatMap<ExportedEntry>((statement): readonly ExportedEntry[] => {
        if (statement.type === 'ExportDefaultDeclaration') {
            return [{ name: 'default', kind: 'value' as const, node: statement }];
        }
        if (statement.type === 'ExportAllDeclaration') {
            const kind = statement.exportKind === 'type' ? ('type' as const) : ('value' as const);
            return [{ name: statement.exported === null ? '*' : exportedIdentifierName(statement.exported), kind, node: statement }];
        }
        if (statement.type !== 'ExportNamedDeclaration') {
            return [];
        }
        const statementKind = statement.exportKind === 'type' ? ('type' as const) : ('value' as const);
        const fromSpecifiers = statement.specifiers.map((specifier) => ({
            name: exportedIdentifierName(specifier.exported),
            kind: statementKind === 'type' || specifier.exportKind === 'type' ? ('type' as const) : ('value' as const),
            node: specifier,
        }));
        const { declaration } = statement;
        if (declaration === null) {
            return fromSpecifiers;
        }
        if (declaration.type === 'VariableDeclaration') {
            return [...fromSpecifiers, ...declaration.declarations.flatMap((declarator) => collectBindingNames(declarator.id).map((name) => ({ name, kind: 'value' as const, node: declarator.id })))];
        }
        if (declaration.type === 'TSModuleDeclaration') {
            return [...fromSpecifiers, ...(declaration.id.type === 'Identifier' ? [{ name: declaration.id.name, kind: statementKind, node: declaration.id }] : [])];
        }
        const kind = declaration.type === 'TSTypeAliasDeclaration' || declaration.type === 'TSInterfaceDeclaration' ? ('type' as const) : statementKind;
        return [...fromSpecifiers, ...(declaration.id === null ? [] : [{ name: declaration.id.name, kind, node: declaration.id }])];
    });

const reportExtraExports = (entries: readonly ExportedEntry[], report: (first: string, name: string, node: ESTree.Node) => void) => {
    const seen = new Set<string>();
    const unique = entries.filter(({ name }) => {
        if (seen.has(name)) {
            return false;
        }
        seen.add(name);
        return true;
    });
    const [first, ...rest] = unique;
    if (first !== undefined) {
        for (const extra of rest) {
            report(first.name, extra.name, extra.node);
        }
    }
};

// --- [RULES] ---------------------------------------------------------------------------

const noReadonlyTypeLiteralWrapper = defineRule({
    meta: {
        type: 'suggestion',
        fixable: 'code',
        docs: {
            description: 'Disallow Readonly<{ ... }> wrappers around object type literals in favor of readonly property modifiers',
        },
        messages: {
            redundantWrapper: 'Write readonly property modifiers directly on the object type literal instead of wrapping it in Readonly<{ ... }>.',
        },
    },
    createOnce: (context) => ({
        TSTypeReference: (node) => {
            if (node.typeName.type !== 'Identifier' || node.typeName.name !== 'Readonly' || node.typeArguments?.params.length !== 1) {
                return;
            }
            const [inner] = node.typeArguments.params;
            if (inner?.type !== 'TSTypeLiteral') {
                return;
            }
            const canFix = inner.members.every((member) => member.type !== 'TSMethodSignature');
            context.report({
                node,
                messageId: 'redundantWrapper',
                ...(canFix
                    ? {
                          fix: (fixer) => [
                              fixer.removeRange([node.range[0], inner.range[0]]),
                              ...inner.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                              fixer.removeRange([inner.range[1], node.range[1]]),
                          ],
                      }
                    : {}),
            });
        },
    }),
});

const preferSchemaOpaque = defineRule({
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Prefer Schema.Opaque classes over module-level Schema.Struct constants paired with typeof X.Type or a same-name interface',
        },
        messages: {
            preferOpaque: 'Declare `class {{name}} extends Schema.Opaque<{{name}}>()(...) {}` instead of pairing `const {{name}} = Schema.Struct(...)` with `typeof {{name}}.Type` or a duplicate interface.',
        },
    },
    createOnce: (context) => {
        const structSchemas = new Set<string>();
        const fieldsRequired = new Set<string>();
        const pending: { readonly node: ESTree.Node; readonly name: string }[] = [];
        return {
            before: () => {
                structSchemas.clear();
                fieldsRequired.clear();
                pending.length = 0;
            },
            Program: (program) => {
                for (const name of collectModuleStructSchemas(program)) {
                    structSchemas.add(name);
                }
            },
            MemberExpression: (node) => {
                if (!node.computed && node.object.type === 'Identifier' && node.property.type === 'Identifier' && node.property.name === 'fields' && structSchemas.has(node.object.name)) {
                    fieldsRequired.add(node.object.name);
                }
            },
            TSQualifiedName: (node) => {
                if (node.left.type === 'Identifier' && node.right.name === 'fields' && structSchemas.has(node.left.name)) {
                    fieldsRequired.add(node.left.name);
                }
            },
            CallExpression: (node) => {
                const [first] = node.arguments;
                if (first?.type === 'Identifier' && structSchemas.has(first.name) && isExecutorCall(node.callee)) {
                    fieldsRequired.add(first.name);
                }
            },
            TSTypeQuery: (node) => {
                if (node.exprName.type !== 'TSQualifiedName' || node.exprName.left.type !== 'Identifier' || node.exprName.right.name !== 'Type') {
                    return;
                }
                const { name } = node.exprName.left;
                if (!structSchemas.has(name)) {
                    return;
                }
                if (node.parent.type === 'TSUnionType' && node.parent.parent.type === 'TSTypeAliasDeclaration') {
                    return;
                }
                pending.push({ node, name });
            },
            TSInterfaceDeclaration: (node) => {
                const isModuleLevel = node.parent.type === 'Program' || node.parent.type === 'ExportNamedDeclaration';
                const { name } = node.id;
                if (!isModuleLevel || !structSchemas.has(name)) {
                    return;
                }
                pending.push({ node: node.id, name });
            },
            'Program:exit': () => {
                for (const { node, name } of pending) {
                    if (!fieldsRequired.has(name)) {
                        context.report({ node, messageId: 'preferOpaque', data: { name } });
                    }
                }
            },
        };
    },
});

const noPackageJsonImport = defineRule({
    meta: {
        type: 'problem',
        docs: {
            description: 'Disallow importing package.json directly',
        },
        messages: {
            disallowed: 'Build helpers read the project manifest from the directory they take instead of importing package.json directly.',
        },
    },
    createOnce: (context) => ({
        ImportDeclaration: (node) => {
            if (isPackageJsonSpecifier(node.source.value)) {
                context.report({ node: node.source, messageId: 'disallowed' });
            }
        },
        ExportNamedDeclaration: (node) => {
            if (node.source !== null && isPackageJsonSpecifier(node.source.value)) {
                context.report({ node: node.source, messageId: 'disallowed' });
            }
        },
        ExportAllDeclaration: (node) => {
            if (isPackageJsonSpecifier(node.source.value)) {
                context.report({ node: node.source, messageId: 'disallowed' });
            }
        },
        ImportExpression: (node) => {
            if (node.source.type === 'Literal' && typeof node.source.value === 'string' && isPackageJsonSpecifier(node.source.value)) {
                context.report({ node: node.source, messageId: 'disallowed' });
            }
        },
    }),
});

const singleExport = defineRule({
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Require each module to expose at most one exported concept name',
        },
        messages: {
            multipleExports: 'Export at most one concept per module (`{{first}}` is already exported; fold `{{name}}` under `{{first}}` or split into its own module).',
        },
    },
    createOnce: (context) => {
        const report = (first: string, name: string, node: ESTree.Node) => {
            context.report({ node, messageId: 'multipleExports', data: { first, name } });
        };
        return {
            Program: (program) => {
                const entries = collectExportedEntries(program.body);
                reportExtraExports(
                    entries.filter(({ kind }) => kind === 'value'),
                    report,
                );
                reportExtraExports(
                    entries.filter(({ kind }) => kind === 'type'),
                    report,
                );
            },
        };
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = definePlugin({
    meta: { name: 'rasm' },
    rules: {
        'no-package-json-import': noPackageJsonImport,
        'no-readonly-type-literal-wrapper': noReadonlyTypeLiteralWrapper,
        'prefer-schema-opaque': preferSchemaOpaque,
        'single-export': singleExport,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
