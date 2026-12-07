import { definePlugin, defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Array, Function, Match, Option, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRUCT_CONSTRUCTORS = ['Struct', 'TaggedStruct', 'StructWithRest'];
const STRUCT_STEPS = ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameOf = (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name);

const structSchemas = (sourceCode: SourceCode): ReadonlySet<string> => {
    const origins = Record.fromIterableWith(
        sourceCode.ast.body.filter((statement) => statement.type === 'ImportDeclaration').flatMap(({ source, specifiers }) => specifiers.map((specifier) => ({ source: source.value, specifier }))),
        (origin) => [origin.specifier.local.name, origin],
    );
    const binding = Match.type<ESTree.Node>().pipe(
        Match.when({ type: 'Identifier' }, ({ name }) => Record.get(origins, name)),
        Match.orElse(() => Option.none()),
    );
    const named = (node: ESTree.Node, sources: readonly string[], names: readonly string[]) => Option.exists(binding(node), ({ source, specifier }) => sources.includes(source) && specifier.type === 'ImportSpecifier' && names.includes(nameOf(specifier.imported)));
    const fromSchema = (node: ESTree.Node, members: readonly string[]) =>
        named(node, ['effect/Schema'], members) ||
        (node.type === 'MemberExpression' && !node.computed && members.includes(node.property.name) && (named(node.object, ['effect'], ['Schema']) || Option.exists(binding(node.object), ({ source, specifier }) => source === 'effect/Schema' && specifier.type === 'ImportNamespaceSpecifier')));
    const isStep = (node: ESTree.Node): boolean => node.type === 'CallExpression' && fromSchema(node.callee, STRUCT_STEPS);
    const isStruct = (node: ESTree.Node): boolean =>
        node.type === 'CallExpression' &&
        (fromSchema(node.callee, STRUCT_CONSTRUCTORS) ||
            (named(node.callee, ['effect', 'effect/Function'], ['pipe']) && Array.matchLeft(node.arguments, { onEmpty: Function.constFalse, onNonEmpty: (schema, steps) => isStruct(schema) && steps.every(isStep) })) ||
            (node.callee.type === 'MemberExpression' && !node.callee.computed && [...STRUCT_STEPS, 'pipe'].includes(node.callee.property.name) && isStruct(node.callee.object) && (node.callee.property.name !== 'pipe' || node.arguments.every(isStep))));
    const isPlain = (node: ESTree.Node | null) => node !== null && isStruct(node) && !Array.window(sourceCode.getTokens(node), 2).some(([token, next]) => token.value === 'suspend' && ['(', '<'].includes(next.value));
    const constant = Match.type<ESTree.VariableDeclarator>().pipe(
        Match.when({ id: { type: 'Identifier' }, init: isPlain }, ({ id }) => [id.name]),
        Match.orElse(Array.empty<string>),
    );
    const member = Match.type<{ readonly owner: string; readonly element: ESTree.ClassElement }>().pipe(
        Match.when({ element: { type: 'PropertyDefinition', static: true, computed: false, key: { type: 'Identifier' }, value: isPlain } }, ({ owner, element }) => [`${owner}.${element.key.name}`]),
        Match.orElse(Array.empty<string>),
    );
    return new Set(
        sourceCode.ast.body.flatMap((statement) =>
            Match.value(statement.type === 'ExportNamedDeclaration' ? statement.declaration : statement).pipe(
                Match.when({ type: 'VariableDeclaration', kind: 'const' }, ({ declarations }) => declarations.flatMap(constant)),
                Match.when({ type: 'ClassDeclaration', id: { type: 'Identifier' } }, ({ id, body }) => body.body.map((element) => ({ owner: id.name, element })).flatMap(member)),
                Match.orElse(Array.empty<string>),
            ),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = definePlugin({
    meta: { name: 'rasm' },
    rules: {
        'no-aliased-binding': defineRule({
            meta: {
                messages: {
                    aliasedImport: 'Avoid renaming `{{imported}}` to `{{local}}`; import the original name directly.',
                    aliasedExport: 'Avoid renaming `{{local}}` to `{{exported}}` on export; declare the symbol with its exported name directly.',
                },
            },
            create: (context) => ({
                ImportDeclaration: ({ specifiers }) => {
                    specifiers
                        .filter((specifier) => specifier.type === 'ImportSpecifier')
                        .filter(({ imported, local }) => nameOf(imported) !== local.name)
                        .forEach((node) => {
                            context.report({ node, messageId: 'aliasedImport', data: { imported: nameOf(node.imported), local: node.local.name } });
                        });
                },
                ExportNamedDeclaration: ({ specifiers }) => {
                    specifiers
                        .filter(({ local, exported }) => nameOf(local) !== nameOf(exported))
                        .forEach((node) => {
                            context.report({ node, messageId: 'aliasedExport', data: { local: nameOf(node.local), exported: nameOf(node.exported) } });
                        });
                },
                ExportAllDeclaration: (node) => {
                    Option.toArray(Option.fromNullishOr(node.exported)).forEach((exported) => {
                        context.report({ node, messageId: 'aliasedExport', data: { local: '*', exported: nameOf(exported) } });
                    });
                },
            }),
        }),
        'no-else-if': defineRule({
            meta: { messages: { noElseIf: 'Replace `else if` chains with `Match`, `Option.match`, `Result.match`, or a typed dispatch table.' } },
            create: (context) => ({
                'IfStatement > IfStatement.alternate': (node) => {
                    context.report({ node, messageId: 'noElseIf' });
                },
            }),
        }),
        'no-eval-worker': defineRule({
            meta: { messages: { noEvalWorker: 'Avoid `new Worker(..., { eval: true })`; pass a dedicated worker module file or use `effect/workers`.' } },
            create: (context) => ({
                "NewExpression:matches([callee.name='Worker'], [callee.computed=false][callee.property.name='Worker']) > ObjectExpression.arguments:nth-child(2) > Property:not([computed=true], [value.raw='false']):matches([key.name='eval'], [key.value='eval'])": (node) => {
                    context.report({ node, messageId: 'noEvalWorker' });
                },
            }),
        }),
        'no-package-json-import': defineRule({
            meta: { messages: { disallowed: 'Build helpers read the project manifest from the directory they take instead of importing package.json directly.' } },
            create: (context) => ({
                ':matches(ImportDeclaration, ExportNamedDeclaration, ExportAllDeclaration, ImportExpression) > Literal.source[value=/^(?:[^?#]*\\x2F)?package\\.json(?:[?#]|$)/]': (node) => {
                    context.report({ node, messageId: 'disallowed' });
                },
            }),
        }),
        'no-readonly-type-literal-wrapper': defineRule({
            meta: { fixable: 'code', messages: { redundantWrapper: 'Write readonly property modifiers directly on the object type literal instead of wrapping it in Readonly<{ ... }>.' } },
            create: (context) => ({
                'TSTypeReference[typeName.name="Readonly"][typeArguments.params.length=1]': (node: ESTree.TSTypeReference) => {
                    node.typeArguments?.params
                        .filter((literal) => literal.type === 'TSTypeLiteral')
                        .forEach((literal) => {
                            context.report({
                                node,
                                messageId: 'redundantWrapper',
                                fix: (fixer) =>
                                    literal.members.some(({ type }) => type === 'TSMethodSignature')
                                        ? []
                                        : [
                                              fixer.removeRange([node.range[0], literal.range[0]]),
                                              ...literal.members.filter((member) => (member.type === 'TSPropertySignature' || member.type === 'TSIndexSignature') && !member.readonly).map((member) => fixer.insertTextBefore(member, 'readonly ')),
                                              fixer.removeRange([literal.range[1], node.range[1]]),
                                          ],
                            });
                        });
                },
            }),
        }),
        'no-trivial-const-alias': defineRule({
            meta: { messages: { trivialAlias: 'Avoid trivial alias `const {{alias}} = {{target}}`; reference `{{target}}` directly.' } },
            create: (context) => ({
                'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"][init.type="Identifier"]:not([id.typeAnnotation], [init.name=/^(?:Infinity|NaN|undefined)$/])': (declarator: ESTree.VariableDeclarator) => {
                    context.sourceCode
                        .getScope(declarator)
                        .references.filter(({ identifier, resolved }) => identifier === declarator.init && (resolved?.references.every((reference) => reference.init || !reference.isWrite()) ?? true))
                        .forEach(({ identifier }) => {
                            context.report({ node: declarator, messageId: 'trivialAlias', data: { alias: context.sourceCode.getText(declarator.id), target: context.sourceCode.getText(identifier) } });
                        });
                },
            }),
        }),
        'prefer-schema-opaque': defineRule({
            meta: { messages: { preferOpaque: 'Declare `{{name}}` as a `Schema.Opaque` class instead of pairing its struct schema with `typeof {{name}}.Type` or a duplicate interface.' } },
            create: (context) => {
                const structs = structSchemas(context.sourceCode);
                const struct = Option.liftPredicate((name: string) => structs.has(name));
                const report = (node: ESTree.Node) => (name: string) => {
                    context.report({ node, messageId: 'preferOpaque', data: { name } });
                };
                return {
                    'TSTypeQuery:not(TSTypeAliasDeclaration > TSUnionType > TSTypeQuery) > TSQualifiedName.exprName[right.name="Type"]': (node: ESTree.TSQualifiedName) => {
                        Option.match(struct(context.sourceCode.getText(node.left)), { onNone: Function.constVoid, onSome: report(node.parent) });
                    },
                    ':matches(Program, ExportNamedDeclaration) > TSInterfaceDeclaration': ({ id }: ESTree.TSInterfaceDeclaration) => {
                        Option.match(struct(id.name), { onNone: Function.constVoid, onSome: report(id) });
                    },
                };
            },
        }),
        'single-export': defineRule({
            meta: { messages: { multipleExports: 'Export at most one concept per module (`{{first}}` is already exported; fold `{{name}}` under `{{first}}` or split into its own module).' } },
            create: (context) => {
                const exported = Match.type<ESTree.Program['body'][number]>().pipe(
                    Match.when({ type: 'ExportDefaultDeclaration' }, (node) => [{ name: 'default', node }]),
                    Match.when({ type: 'ExportAllDeclaration' }, (node) => [{ name: Option.match(Option.fromNullishOr(node.exported), { onNone: () => `*:${node.source.value}`, onSome: nameOf }), node }]),
                    Match.when({ type: 'ExportNamedDeclaration' }, (node) => [
                        ...node.specifiers.map((specifier) => ({ name: nameOf(specifier.exported), node: specifier })),
                        ...Option.toArray(Option.fromNullishOr(node.declaration))
                            .flatMap((declaration) => context.sourceCode.getDeclaredVariables(declaration))
                            .filter(({ scope }) => scope === context.sourceCode.getScope(node))
                            .flatMap(({ identifiers }) => identifiers)
                            .map((identifier) => ({ name: identifier.name, node: identifier })),
                    ]),
                    Match.orElse(() => []),
                );
                return {
                    Program: ({ body }) => {
                        Array.matchLeft(
                            Array.dedupeWith(body.flatMap<{ readonly name: string; readonly node: ESTree.Node }>(exported), (left, right) => left.name === right.name),
                            {
                                onEmpty: Function.constVoid,
                                onNonEmpty: (first, rest) => {
                                    rest.forEach(({ name, node }) => {
                                        context.report({ node, messageId: 'multipleExports', data: { first: first.name, name } });
                                    });
                                },
                            },
                        );
                    },
                };
            },
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
