import type { RuleTester } from 'oxlint/plugins-dev';

// --- [TYPES] ---------------------------------------------------------------------------

type Rule = Parameters<RuleTester['run']>[1];
type CreateRule = Extract<Rule, { readonly create: (...args: never[]) => unknown }>;
type Plugin = { readonly meta: { readonly name: string }; readonly rules: Readonly<Record<string, Rule>> };
type Visitor = ReturnType<CreateRule['create']>;
type ProgramNode = Parameters<NonNullable<Visitor['Program']>>[0];
type StatementNode = ProgramNode['body'][number];
type VariableDeclarationNode = Extract<StatementNode, { readonly type: 'VariableDeclaration' }>;
type VariableDeclaratorNode = VariableDeclarationNode['declarations'][number];
type ExpressionNode = NonNullable<VariableDeclaratorNode['init']>;
type ImportDeclarationNode = Extract<StatementNode, { readonly type: 'ImportDeclaration' }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALLOWED_STRUCT_CHAINS = new Set(['annotate', 'check', 'mapFields']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPackageJsonSpecifier = (specifier: string) => {
    const bare = specifier.split('?', 1)[0] ?? specifier;
    return bare === 'package.json' || bare.endsWith('/package.json');
};

const collectSchemaBindings = (statements: ProgramNode['body']) => {
    const valueImports = statements.filter((statement): statement is ImportDeclarationNode => statement.type === 'ImportDeclaration' && statement.importKind !== 'type');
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
    const structFns = new Set(
        valueImports
            .filter((declaration) => declaration.source.value === 'effect/Schema')
            .flatMap((declaration) => declaration.specifiers)
            .flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && specifier.imported.name === 'Struct' ? [specifier.local.name] : [])),
    );
    return { namespaces, structFns };
};

const isPlainStructSchema = (expr: ExpressionNode, namespaces: ReadonlySet<string>, structFns: ReadonlySet<string>): boolean => {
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
    return ALLOWED_STRUCT_CHAINS.has(method) ? isPlainStructSchema(expr.callee.object, namespaces, structFns) : false;
};

const moduleVariableDeclarations = (statements: ProgramNode['body']): readonly VariableDeclarationNode[] =>
    statements.flatMap((statement) => {
        if (statement.type === 'VariableDeclaration') {
            return [statement];
        }
        if (statement.type === 'ExportNamedDeclaration' && statement.declaration?.type === 'VariableDeclaration') {
            return [statement.declaration];
        }
        return [];
    });

const collectModuleStructSchemas = (program: ProgramNode): ReadonlySet<string> => {
    const { namespaces, structFns } = collectSchemaBindings(program.body);
    if (namespaces.size === 0 && structFns.size === 0) {
        return new Set();
    }
    return new Set(
        moduleVariableDeclarations(program.body)
            .filter((declaration) => declaration.kind === 'const')
            .flatMap((declaration) => declaration.declarations)
            .flatMap((declarator) => (declarator.id.type === 'Identifier' && declarator.init !== null && isPlainStructSchema(declarator.init, namespaces, structFns) ? [declarator.id.name] : [])),
    );
};

// --- [RULES] ---------------------------------------------------------------------------

const noReadonlyTypeLiteralWrapper: CreateRule = {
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
    create: (context) => ({
        TSTypeReference: (node) => {
            if (node.typeName.type !== 'Identifier' || node.typeName.name !== 'Readonly' || node.typeArguments?.params.length !== 1) {
                return;
            }
            const [inner] = node.typeArguments.params;
            if (inner?.type !== 'TSTypeLiteral') {
                return;
            }
            context.report({
                node,
                messageId: 'redundantWrapper',
                fix: (fixer) => [
                    fixer.removeRange([node.range[0], inner.range[0]]),
                    ...inner.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                    fixer.removeRange([inner.range[1], node.range[1]]),
                ],
            });
        },
    }),
};

const preferSchemaOpaque: CreateRule = {
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Prefer Schema.Opaque classes over module-level Schema.Struct constants paired with typeof X.Type or a same-name interface',
        },
        messages: {
            preferOpaque: 'Declare `class {{name}} extends Schema.Opaque<{{name}}>()(...) {}` instead of pairing `const {{name}} = Schema.Struct(...)` with `typeof {{name}}.Type` or a duplicate interface.',
        },
    },
    create: (context) => {
        const structSchemas = new Set<string>();
        return {
            Program: (program) => {
                for (const name of collectModuleStructSchemas(program)) {
                    structSchemas.add(name);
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
                context.report({ node, messageId: 'preferOpaque', data: { name } });
            },
            TSInterfaceDeclaration: (node) => {
                const isModuleLevel = node.parent.type === 'Program' || node.parent.type === 'ExportNamedDeclaration';
                const { name } = node.id;
                if (!isModuleLevel || !structSchemas.has(name)) {
                    return;
                }
                context.report({ node: node.id, messageId: 'preferOpaque', data: { name } });
            },
        };
    },
};

const noPackageJsonImport: CreateRule = {
    meta: {
        type: 'problem',
        docs: {
            description: 'Disallow importing package.json directly',
        },
        messages: {
            disallowed: 'Build helpers read the project manifest from the directory they take instead of importing package.json directly.',
        },
    },
    create: (context) => ({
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
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin: Plugin = {
    meta: { name: 'rasm' },
    rules: {
        'no-package-json-import': noPackageJsonImport,
        'no-readonly-type-literal-wrapper': noReadonlyTypeLiteralWrapper,
        'prefer-schema-opaque': preferSchemaOpaque,
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
