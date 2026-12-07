import { definePlugin, defineRule, type ESTree, type Scope } from '@oxlint/plugins';
import { Array, Function, Match, Option, Predicate, Record, Result } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ExportedEntry {
    readonly name: string;
    readonly node: ESTree.Node;
}

interface SchemaBindings {
    readonly namespaces: ReadonlySet<string>;
    readonly structFunctions: ReadonlySet<string>;
    readonly pipeStepFunctions: ReadonlySet<string>;
    readonly pipeCombinators: ReadonlySet<string>;
}

interface OpaquePendingEntry {
    readonly node: ESTree.Node;
    readonly name: string;
    readonly messageId: 'preferOpaque' | 'preferStaticOpaque';
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRUCT_CONSTRUCTORS = new Set(['Struct', 'TaggedStruct', 'StructWithRest']);
const ALLOWED_STRUCT_CHAINS = new Set(['annotate', 'check', 'mapFields']);
const STRUCT_PRESERVING_PIPE_STEPS = new Set(['annotate', 'brand', 'check', 'encodeKeys', 'mapFields']);
const NON_ALIAS_IDENTIFIERS = new Set(['Infinity', 'NaN', 'undefined']);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [AST_HELPERS]

const isPackageJsonSpecifier = (specifier: string): boolean => {
    const bare = specifier.split(/[?#]/u, 1)[0] ?? specifier;
    return bare === 'package.json' || bare.endsWith('/package.json');
};

const exportedIdentifierName = (node: ESTree.IdentifierName | ESTree.StringLiteral): string => (node.type === 'Identifier' ? node.name : node.value);

const collectSchemaBindings = (statements: readonly ESTree.Statement[], constructors: ReadonlySet<string>): SchemaBindings => {
    const valueImports = statements.filter((statement): statement is ESTree.ImportDeclaration => statement.type === 'ImportDeclaration' && statement.importKind !== 'type');
    const namespaces = new Set(
        valueImports.flatMap((declaration) =>
            Match.value(declaration.source.value).pipe(
                Match.when('effect', () => declaration.specifiers.flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && specifier.imported.name === 'Schema' ? [specifier.local.name] : []))),
                Match.when('effect/Schema', () => declaration.specifiers.flatMap((specifier) => (specifier.type === 'ImportNamespaceSpecifier' ? [specifier.local.name] : []))),
                Match.orElse(Array.empty<string>),
            ),
        ),
    );
    const schemaSpecifiers = valueImports.filter((declaration) => declaration.source.value === 'effect/Schema').flatMap((declaration) => declaration.specifiers);
    const structFunctions = new Set(schemaSpecifiers.flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && constructors.has(specifier.imported.name) ? [specifier.local.name] : [])));
    const pipeStepFunctions = new Set(schemaSpecifiers.flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && STRUCT_PRESERVING_PIPE_STEPS.has(specifier.imported.name) ? [specifier.local.name] : [])));
    const pipeCombinators = new Set(
        valueImports
            .filter((declaration) => declaration.source.value === 'effect' || declaration.source.value === 'effect/Function')
            .flatMap((declaration) => declaration.specifiers.flatMap((specifier) => (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && specifier.imported.type === 'Identifier' && specifier.imported.name === 'pipe' ? [specifier.local.name] : []))),
    );
    return { namespaces, structFunctions, pipeStepFunctions, pipeCombinators };
};

const isStructPreservingPipeStep = (argument: ESTree.Argument, namespaces: ReadonlySet<string>, pipeStepFunctions: ReadonlySet<string>): boolean =>
    argument.type === 'CallExpression' &&
    Match.value(argument.callee).pipe(
        Match.when({ type: 'Identifier' }, (callee) => pipeStepFunctions.has(callee.name)),
        Match.when({ type: 'MemberExpression', computed: false }, (callee) => callee.object.type === 'Identifier' && namespaces.has(callee.object.name) && callee.property.type === 'Identifier' && STRUCT_PRESERVING_PIPE_STEPS.has(callee.property.name)),
        Match.orElse(() => false),
    );

const isPlainStructSchema = (expression: ESTree.Expression, bindings: SchemaBindings, constructors: ReadonlySet<string>): boolean =>
    expression.type === 'CallExpression' &&
    Match.value(expression.callee).pipe(
        Match.when(
            { type: 'Identifier' },
            (callee) =>
                bindings.structFunctions.has(callee.name) ||
                (bindings.pipeCombinators.has(callee.name) &&
                    Array.matchLeft(expression.arguments, {
                        onEmpty: Function.constFalse,
                        onNonEmpty: (first, rest) => first.type !== 'SpreadElement' && isPlainStructSchema(first, bindings, constructors) && rest.every((argument) => isStructPreservingPipeStep(argument, bindings.namespaces, bindings.pipeStepFunctions)),
                    })),
        ),
        Match.when({ type: 'MemberExpression', computed: false, property: { type: 'Identifier' } }, (callee) =>
            Match.value(callee.property.name).pipe(
                Match.when(
                    (method) => constructors.has(method),
                    () => callee.object.type === 'Identifier' && bindings.namespaces.has(callee.object.name),
                ),
                Match.when('pipe', () => expression.arguments.every((argument) => isStructPreservingPipeStep(argument, bindings.namespaces, bindings.pipeStepFunctions)) && isPlainStructSchema(callee.object, bindings, constructors)),
                Match.when(
                    (method) => ALLOWED_STRUCT_CHAINS.has(method),
                    () => isPlainStructSchema(callee.object, bindings, constructors),
                ),
                Match.orElse(() => false),
            ),
        ),
        Match.orElse(() => false),
    );

const isAstRecord = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && 'type' in value && Predicate.isString(value['type']);

const containsSuspendCall = (node: unknown): boolean =>
    isAstRecord(node) &&
    ((node['type'] === 'CallExpression' &&
        isAstRecord(node['callee']) &&
        ((node['callee']['type'] === 'Identifier' && node['callee']['name'] === 'suspend') ||
            (node['callee']['type'] === 'MemberExpression' && node['callee']['computed'] === false && isAstRecord(node['callee']['property']) && node['callee']['property']['type'] === 'Identifier' && node['callee']['property']['name'] === 'suspend'))) ||
        Record.toEntries(node).some(([key, value]) => key !== 'parent' && key !== 'range' && key !== 'loc' && (Array.isArray(value) ? value.some(containsSuspendCall) : containsSuspendCall(value))));

const moduleVariableDeclarations = (statements: readonly ESTree.Statement[]): readonly ESTree.VariableDeclaration[] =>
    statements.flatMap((statement) =>
        Match.value(statement).pipe(
            Match.when({ type: 'VariableDeclaration' }, (declaration) => [declaration]),
            Match.when({ type: 'ExportNamedDeclaration' }, ({ declaration }) => (declaration?.type === 'VariableDeclaration' ? [declaration] : [])),
            Match.orElse(Array.empty<ESTree.VariableDeclaration>),
        ),
    );

const moduleClassDeclarations = (statements: readonly ESTree.Statement[]): readonly ESTree.Class[] =>
    statements.flatMap((statement) =>
        Match.value(statement).pipe(
            Match.when({ type: 'ClassDeclaration' }, (declaration) => [declaration]),
            Match.when({ type: 'ExportNamedDeclaration' }, ({ declaration }) => (declaration?.type === 'ClassDeclaration' ? [declaration] : [])),
            Match.orElse(Array.empty<ESTree.Class>),
        ),
    );

const collectClassStaticStructs = (classDeclaration: ESTree.Class, bindings: SchemaBindings, constructors: ReadonlySet<string>): readonly string[] => {
    const className = classDeclaration.id?.name;
    return className === undefined
        ? []
        : classDeclaration.body.body.flatMap((member) =>
              member.type === 'PropertyDefinition' && member.static && !member.computed && member.key.type === 'Identifier' && member.value !== null && isPlainStructSchema(member.value, bindings, constructors) && !containsSuspendCall(member.value) ? [`${className}.${member.key.name}`] : [],
          );
};

const collectModuleStructSchemas = (program: ESTree.Program): { readonly structSchemas: ReadonlySet<string>; readonly staticStructSchemas: ReadonlySet<string> } => {
    const bindings = collectSchemaBindings(program.body, STRUCT_CONSTRUCTORS);
    const hasSchema = bindings.namespaces.size > 0 || bindings.structFunctions.size > 0;
    const structSchemas = new Set(
        hasSchema
            ? moduleVariableDeclarations(program.body)
                  .filter((declaration) => declaration.kind === 'const')
                  .flatMap((declaration) => declaration.declarations)
                  .flatMap((declarator) => (declarator.id.type === 'Identifier' && declarator.init !== null && isPlainStructSchema(declarator.init, bindings, STRUCT_CONSTRUCTORS) && !containsSuspendCall(declarator.init) ? [declarator.id.name] : []))
            : [],
    );
    const staticStructSchemas = new Set(hasSchema ? moduleClassDeclarations(program.body).flatMap((classDeclaration) => collectClassStaticStructs(classDeclaration, bindings, STRUCT_CONSTRUCTORS)) : []);
    return { structSchemas, staticStructSchemas };
};

const isExecutorCall = (callee: ESTree.Expression): boolean =>
    Match.value(callee).pipe(
        Match.when({ type: 'Identifier' }, (node) => node.name === 'executor'),
        Match.when({ type: 'MemberExpression', computed: false }, (node) => node.object.type === 'Identifier' && node.object.name === 'executor' && node.property.type === 'Identifier' && node.property.name === 'batch'),
        Match.orElse(() => false),
    );

const collectBindingNames = (pattern: ESTree.BindingPattern | ESTree.BindingRestElement): readonly string[] =>
    Match.value(pattern).pipe(
        Match.when({ type: 'Identifier' }, (node) => [node.name]),
        Match.when({ type: 'AssignmentPattern' }, (node) => collectBindingNames(node.left)),
        Match.when({ type: 'RestElement' }, (node) => collectBindingNames(node.argument)),
        Match.when({ type: 'ArrayPattern' }, (node) => node.elements.flatMap((element) => (element === null ? [] : collectBindingNames(element)))),
        Match.when({ type: 'ObjectPattern' }, (node) => node.properties.flatMap((property) => (property.type === 'RestElement' ? collectBindingNames(property.argument) : collectBindingNames(property.value)))),
        Match.exhaustive,
    );

const variableDeclarationEntries = (declaration: ESTree.VariableDeclaration): readonly ExportedEntry[] => declaration.declarations.flatMap((declarator) => collectBindingNames(declarator.id).map((name) => ({ name, node: declarator.id })));

const collectExportedEntries = (statements: readonly ESTree.Statement[]): readonly ExportedEntry[] =>
    statements.flatMap((statement): readonly ExportedEntry[] =>
        Match.value(statement).pipe(
            Match.when({ type: 'ExportDefaultDeclaration' }, (node) => [{ name: 'default', node }]),
            Match.when({ type: 'ExportAllDeclaration' }, (node) => [{ name: node.exported === null ? `*:${node.source.value}` : exportedIdentifierName(node.exported), node }]),
            Match.when({ type: 'ExportNamedDeclaration' }, ({ specifiers, declaration }) => {
                const fromSpecifiers: readonly ExportedEntry[] = specifiers.map((specifier) => ({ name: exportedIdentifierName(specifier.exported), node: specifier }));
                const fromDeclaration: readonly ExportedEntry[] =
                    declaration === null
                        ? []
                        : Match.value(declaration).pipe(
                              Match.when({ type: 'VariableDeclaration' }, variableDeclarationEntries),
                              Match.when({ type: 'TSModuleDeclaration' }, (moduleDeclaration) => (moduleDeclaration.id.type === 'Identifier' ? [{ name: moduleDeclaration.id.name, node: moduleDeclaration.id }] : [])),
                              Match.orElse((namedDeclaration) => (namedDeclaration.id === null ? [] : [{ name: namedDeclaration.id.name, node: namedDeclaration.id }])),
                          );
                return [...fromSpecifiers, ...fromDeclaration];
            }),
            Match.orElse(Array.empty<ExportedEntry>),
        ),
    );

const uniqueExports = (entries: readonly ExportedEntry[]): readonly ExportedEntry[] => Array.dedupeWith(entries, (left, right) => left.name === right.name);

const qualifiedNamePath = (name: ESTree.TSTypeName): Option.Option<string> =>
    Match.value(name).pipe(
        Match.when({ type: 'Identifier' }, (id) => Option.some(id.name)),
        Match.when({ type: 'TSQualifiedName' }, (qualified) => Option.map(qualifiedNamePath(qualified.left), (prefix) => `${prefix}.${qualified.right.name}`)),
        Match.orElse(Option.none<string>),
    );

const memberExpressionPath = (node: ESTree.Expression | ESTree.Super): Option.Option<string> =>
    Match.value(node).pipe(
        Match.when({ type: 'Identifier' }, (id) => Option.some(id.name)),
        Match.when({ type: 'MemberExpression', computed: false, property: { type: 'Identifier' } }, (member) => Option.map(memberExpressionPath(member.object), (prefix) => `${prefix}.${member.property.name}`)),
        Match.orElse(Option.none<string>),
    );

const isWorkerCallee = (callee: ESTree.Expression): boolean =>
    Match.value(callee).pipe(
        Match.when({ type: 'Identifier' }, (node) => node.name === 'Worker'),
        Match.when({ type: 'MemberExpression', computed: false, property: { type: 'Identifier' } }, (node) => node.property.name === 'Worker'),
        Match.orElse(() => false),
    );

const isEvalProperty = (property: ESTree.ObjectPropertyKind): boolean =>
    property.type === 'Property' && !property.computed && ((property.key.type === 'Identifier' && property.key.name === 'eval') || (property.key.type === 'Literal' && property.key.value === 'eval')) && !(property.value.type === 'Literal' && property.value.value === false);

const isStableBinding = (scope: Scope, identifier: ESTree.IdentifierReference): boolean =>
    Option.fromUndefinedOr(scope.references.find((reference) => reference.identifier === identifier)).pipe(
        Option.flatMapNullishOr((reference) => reference.resolved),
        Option.match({ onNone: () => true, onSome: (variable) => variable.references.every((reference) => reference.init || !reference.isWrite()) }),
    );

const whenSome = <A>(option: Option.Option<A>, run: (value: A) => void): void => Option.match(option, { onNone: Function.constVoid, onSome: run });

// --- [RULES]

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
            const inner = node.typeName.type === 'Identifier' && node.typeName.name === 'Readonly' && node.typeArguments?.params.length === 1 ? node.typeArguments.params[0] : undefined;
            const target = inner?.type === 'TSTypeLiteral' ? inner : undefined;
            whenSome(Option.fromUndefinedOr(target), (literal) => {
                const canFix = literal.members.every((member) => member.type !== 'TSMethodSignature');
                context.report({
                    node,
                    messageId: 'redundantWrapper',
                    ...(canFix
                        ? {
                              fix: (fixer) => [
                                  fixer.removeRange([node.range[0], literal.range[0]]),
                                  ...literal.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                                  fixer.removeRange([literal.range[1], node.range[1]]),
                              ],
                          }
                        : {}),
                });
            });
        },
    }),
});

const preferSchemaOpaque = defineRule({
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Prefer Schema.Opaque classes over Schema.Struct constants paired with typeof X.Type or a same-name interface',
        },
        messages: {
            preferOpaque: 'Declare `class {{name}} extends Schema.Opaque<{{name}}>()(...) {}` instead of pairing `const {{name}} = Schema.Struct(...)` with `typeof {{name}}.Type` or a duplicate interface.',
            preferStaticOpaque: 'Declare a `Schema.Opaque` class instead of pairing static `{{name}} = Schema.Struct(...)` with `typeof {{name}}.Type`.',
        },
    },
    createOnce: (context) => {
        const fieldsRequired = new Set<string>();
        const pending: OpaquePendingEntry[] = [];
        let structSchemas: ReadonlySet<string> = new Set();
        let staticStructSchemas: ReadonlySet<string> = new Set();
        const isKnownStruct = (name: string): boolean => structSchemas.has(name) || staticStructSchemas.has(name);
        const requireFields = (name: string) => {
            fieldsRequired.add(name);
        };
        const queue = (entry: OpaquePendingEntry) => {
            pending.push(entry);
        };
        return {
            before: () => {
                structSchemas = new Set();
                staticStructSchemas = new Set();
                fieldsRequired.clear();
                pending.length = 0;
            },
            Program: (program) => {
                ({ structSchemas, staticStructSchemas } = collectModuleStructSchemas(program));
            },
            MemberExpression: (node) => {
                whenSome(!node.computed && node.property.type === 'Identifier' && node.property.name === 'fields' ? Option.filter(memberExpressionPath(node.object), isKnownStruct) : Option.none(), requireFields);
            },
            TSQualifiedName: (node) => {
                whenSome(node.right.name === 'fields' ? Option.filter(qualifiedNamePath(node.left), isKnownStruct) : Option.none(), requireFields);
            },
            CallExpression: (node) => {
                const [first] = node.arguments;
                const target = first?.type === 'Identifier' && structSchemas.has(first.name) && isExecutorCall(node.callee) ? first.name : undefined;
                whenSome(Option.fromUndefinedOr(target), requireFields);
            },
            TSTypeQuery: (node) => {
                const isUnionMemberAlias = node.parent.type === 'TSUnionType' && node.parent.parent.type === 'TSTypeAliasDeclaration';
                const entry = Option.flatMap(node.exprName.type === 'TSQualifiedName' && node.exprName.right.name === 'Type' ? qualifiedNamePath(node.exprName.left) : Option.none(), (target) =>
                    Match.value({
                        directStruct: !isUnionMemberAlias && structSchemas.has(target),
                        staticStruct: !isUnionMemberAlias && staticStructSchemas.has(target),
                    }).pipe(
                        Match.when({ directStruct: true }, () => Option.some<OpaquePendingEntry>({ node, name: target, messageId: 'preferOpaque' })),
                        Match.when({ staticStruct: true }, () => Option.some<OpaquePendingEntry>({ node, name: target, messageId: 'preferStaticOpaque' })),
                        Match.orElse(Option.none<OpaquePendingEntry>),
                    ),
                );
                whenSome(entry, queue);
            },
            TSInterfaceDeclaration: (node) => {
                const isModuleLevel = node.parent.type === 'Program' || node.parent.type === 'ExportNamedDeclaration';
                const target = isModuleLevel && structSchemas.has(node.id.name) ? node.id.name : undefined;
                whenSome(Option.fromUndefinedOr(target), (name) => queue({ node: node.id, name, messageId: 'preferOpaque' }));
            },
            'Program:exit': () => {
                pending
                    .filter(({ name }) => !fieldsRequired.has(name))
                    .forEach(({ node, name, messageId }) => {
                        context.report({ node, messageId, data: { name } });
                    });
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
    createOnce: (context) => {
        const reportIfManifest = (source: ESTree.StringLiteral | null) => {
            whenSome(Option.fromNullishOr(source).pipe(Option.filter(({ value }) => isPackageJsonSpecifier(value))), (node) => context.report({ node, messageId: 'disallowed' }));
        };
        return {
            ImportDeclaration: (node) => reportIfManifest(node.source),
            ExportNamedDeclaration: (node) => reportIfManifest(node.source),
            ExportAllDeclaration: (node) => reportIfManifest(node.source),
            ImportExpression: (node) => {
                whenSome(Option.fromUndefinedOr(node.source.type === 'Literal' && Predicate.isString(node.source.value) && isPackageJsonSpecifier(node.source.value) ? node.source : undefined), (source) => context.report({ node: source, messageId: 'disallowed' }));
            },
        };
    },
});

const singleExport = defineRule({
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Require each module to expose at most one exported concept name across both values and types',
        },
        messages: {
            multipleExports: 'Export at most one concept per module (`{{first}}` is already exported; fold `{{name}}` under `{{first}}` or split into its own module).',
        },
    },
    createOnce: (context) => ({
        Program: (program) => {
            const unique = uniqueExports(collectExportedEntries(program.body));
            Array.matchLeft(unique, {
                onEmpty: () => undefined,
                onNonEmpty: (first, rest) => {
                    rest.forEach((extra) => {
                        context.report({ node: extra.node, messageId: 'multipleExports', data: { first: first.name, name: extra.name } });
                    });
                },
            });
        },
    }),
});

const noAliasedBinding = defineRule({
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Disallow renamed import and export specifiers and namespace imports named apart from their module',
        },
        messages: {
            aliasedImport: 'Avoid renaming `{{imported}}` to `{{local}}`; import the original name directly.',
            aliasedNamespace: 'Import the members `{{local}}` reads from `{{source}}` by name; a namespace import spells the module name it publishes.',
            aliasedExport: 'Avoid renaming `{{local}}` to `{{exported}}` on export; declare the symbol with its exported name directly.',
        },
    },
    createOnce: (context) => ({
        ImportSpecifier: (node) => {
            const imported = exportedIdentifierName(node.imported);
            whenSome(Option.fromUndefinedOr(imported === node.local.name ? undefined : { imported, local: node.local.name }), (data) => context.report({ node, messageId: 'aliasedImport', data }));
        },
        ImportDeclaration: (node) => {
            node.specifiers
                .filter((specifier) => specifier.type === 'ImportNamespaceSpecifier' && !(specifier.local.name === node.source.value.split('/').at(-1) && /^\p{Lu}/u.test(specifier.local.name)))
                .forEach((specifier) => {
                    context.report({ node: specifier, messageId: 'aliasedNamespace', data: { local: specifier.local.name, source: node.source.value } });
                });
        },
        ExportSpecifier: (node) => {
            const local = exportedIdentifierName(node.local);
            const exported = exportedIdentifierName(node.exported);
            whenSome(Option.fromUndefinedOr(local === exported ? undefined : { local, exported }), (data) => context.report({ node, messageId: 'aliasedExport', data }));
        },
        ExportAllDeclaration: (node) => {
            whenSome(Option.fromNullishOr(node.exported), (exported) => context.report({ node, messageId: 'aliasedExport', data: { local: '*', exported: exportedIdentifierName(exported) } }));
        },
    }),
});

const noElseIf = defineRule({
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Disallow else-if chains in favor of Match, Option/Result combinators, or typed dispatch tables',
        },
        messages: {
            noElseIf: 'Replace `else if` chains with `Match`, `Option.match`, `Result.match`, or a typed dispatch table.',
        },
    },
    createOnce: (context) => ({
        IfStatement: (node) => {
            whenSome(Option.fromNullishOr(node.alternate).pipe(Option.filter((alternate) => alternate.type === 'IfStatement')), (alternate) => context.report({ node: alternate, messageId: 'noElseIf' }));
        },
    }),
});

const noEvalWorker = defineRule({
    meta: {
        type: 'problem',
        docs: {
            description: 'Disallow `new Worker(..., { eval: true })` inline string worker evaluation',
        },
        messages: {
            noEvalWorker: 'Avoid `new Worker(..., { eval: true })`; pass a dedicated worker module file or use `effect/workers`.',
        },
    },
    createOnce: (context) => ({
        NewExpression: (node) => {
            const options = isWorkerCallee(node.callee) ? node.arguments[1] : undefined;
            const evalProperty = options?.type === 'ObjectExpression' ? options.properties.find(isEvalProperty) : undefined;
            whenSome(Option.fromUndefinedOr(evalProperty), (property) => context.report({ node: property, messageId: 'noEvalWorker' }));
        },
    }),
});

const noTrivialConstAlias = defineRule({
    meta: {
        type: 'suggestion',
        docs: {
            description: 'Disallow `const a = b` aliases of a binding that is never reassigned',
        },
        messages: {
            trivialAlias: 'Avoid trivial alias `const {{alias}} = {{target}}`; reference `{{target}}` directly.',
        },
    },
    createOnce: (context) => ({
        VariableDeclaration: (node) => {
            const declarators = node.kind === 'const' ? node.declarations : [];
            Array.filterMap(declarators, (declarator) =>
                declarator.id.type === 'Identifier' && (declarator.id.typeAnnotation === null || declarator.id.typeAnnotation === undefined) && declarator.init?.type === 'Identifier' && !NON_ALIAS_IDENTIFIERS.has(declarator.init.name) && isStableBinding(context.sourceCode.getScope(declarator), declarator.init)
                    ? Result.succeed({ declarator, alias: declarator.id.name, target: declarator.init.name })
                    : Result.failVoid,
            ).forEach(({ declarator, alias, target }) => {
                context.report({ node: declarator, messageId: 'trivialAlias', data: { alias, target } });
            });
        },
    }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = definePlugin({
    meta: { name: 'rasm' },
    rules: {
        'no-aliased-binding': noAliasedBinding,
        'no-else-if': noElseIf,
        'no-eval-worker': noEvalWorker,
        'no-package-json-import': noPackageJsonImport,
        'no-readonly-type-literal-wrapper': noReadonlyTypeLiteralWrapper,
        'no-trivial-const-alias': noTrivialConstAlias,
        'prefer-schema-opaque': preferSchemaOpaque,
        'single-export': singleExport,
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
