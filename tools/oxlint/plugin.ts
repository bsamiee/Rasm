import { isIdentifierName, isKeyword, isStrictBindReservedWord } from '@babel/helper-validator-identifier';
import { definePlugin, defineRule, type ESTree, type SourceCode, type Variable } from '@oxlint/plugins';
import { Array, Function, Match, Number, Option, Predicate, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRUCT_CONSTRUCTORS = ['Struct', 'TaggedStruct', 'StructWithRest'];
const STRUCT_STEPS = ['annotate', 'brand', 'check', 'encodeKeys', 'mapFields'];
const EXPORT_READERS = new Set(['ExportDefaultDeclaration', 'ExportSpecifier', 'TSExportAssignment']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameOf = (node: ESTree.ModuleExportName): string => (node.type === 'Literal' ? node.value : node.name);
const bindable = (name: string) => isIdentifierName(name) && !isKeyword(name) && !isStrictBindReservedWord(name, true);
const isExported = ({ references }: Variable) => references.some(({ identifier }) => EXPORT_READERS.has(identifier.parent.type));
const generic = (node: { readonly typeParameters?: ESTree.TSTypeParameterDeclaration | null }) => Predicate.isNotNullish(node.typeParameters);
const keyOf = Match.type<ESTree.ObjectProperty['key']>().pipe(
    Match.when({ type: 'Identifier' }, ({ name }) => Option.some(name)),
    Match.when({ type: 'Literal', value: Predicate.or(Predicate.isString, Predicate.isNumber) }, ({ value }) => Option.some(`${value}`)),
    Match.orElse(() => Option.none()),
);
const holderDepth = (sourceCode: SourceCode, node: ESTree.Node): Option.Option<number> =>
    Match.value(node.parent).pipe(
        Match.when({ type: 'Property', value: (value: unknown) => value === node }, (property) => Option.map(holderDepth(sourceCode, property.parent), Number.increment)),
        Match.when({ type: 'PropertyDefinition', static: true, value: (value: unknown) => value === node }, (definition) =>
            Option.fromNullishOr(definition.parent.parent).pipe(
                Option.flatMap((holder) => holderDepth(sourceCode, holder)),
                Option.map(Number.increment),
            ),
        ),
        Match.when({ type: Match.is('TSAsExpression', 'TSSatisfiesExpression', 'VariableDeclaration') }, (parent) => holderDepth(sourceCode, parent)),
        Match.when({ type: 'VariableDeclarator', init: (init: unknown) => init === node }, (declarator) => holderDepth(sourceCode, declarator.parent)),
        Match.when({ type: 'CallExpression', callee: { type: 'MemberExpression', computed: false, object: { type: 'Identifier', name: 'Object' }, property: { name: 'assign' } }, arguments: (values: readonly unknown[]) => values.includes(node) }, (call) =>
            Option.filter(holderDepth(sourceCode, call), () => sourceCode.isGlobalReference(call.callee.object)),
        ),
        Match.when({ type: Match.is('ExportDefaultDeclaration', 'ExportNamedDeclaration') }, () => Option.some(0)),
        Match.when({ type: 'Program' }, () => Option.liftPredicate(0, () => sourceCode.getDeclaredVariables(node).some(isExported))),
        Match.orElse(() => Option.none()),
    );
const importsOf = (sourceCode: SourceCode) => {
    const origins = Record.fromIterableWith(
        sourceCode.ast.body.filter((statement) => statement.type === 'ImportDeclaration').flatMap(({ source, specifiers }) => specifiers.map((specifier) => ({ source: source.value, specifier }))),
        (origin) => [origin.specifier.local.name, origin],
    );
    return (node: ESTree.Node, sources: readonly string[], names: readonly string[]) => node.type === 'Identifier' && Option.exists(Record.get(origins, node.name), ({ source, specifier }) => sources.includes(source) && specifier.type === 'ImportSpecifier' && names.includes(nameOf(specifier.imported)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = definePlugin({
    meta: { name: 'rasm' },
    rules: {
        'max-params': defineRule({
            meta: { messages: { maxParams: 'Take one record keyed by role in place of {{count}} positional parameters; a signature the repository owns takes three at most.' } },
            create: (context) => ({
                ':matches(FunctionDeclaration, FunctionExpression, ArrowFunctionExpression, TSDeclareFunction, TSEmptyBodyFunctionExpression, TSFunctionType, TSConstructorType, TSMethodSignature, TSCallSignatureDeclaration, TSConstructSignatureDeclaration)': (
                    node: Extract<ESTree.Node, { readonly params: readonly ESTree.ParamPattern[] }>,
                ) => {
                    const holder = Match.value(node.parent).pipe(
                        Match.when({ type: 'Property', parent: { type: 'ObjectExpression' } }, ({ parent }) => parent),
                        Match.orElse(() => node),
                    );
                    const fixed = Match.value({ member: node.parent, call: holder.parent }).pipe(
                        Match.when({ member: { override: true } }, Function.constTrue),
                        Match.when(
                            { member: { type: Match.is('MethodDefinition', 'PropertyDefinition'), static: false, accessibility: Predicate.isNullish, key: { type: 'Identifier' }, parent: { parent: { implements: (list?: readonly unknown[]) => list !== undefined && Array.isReadonlyArrayNonEmpty(list) } } } },
                            Function.constTrue,
                        ),
                        Match.when(
                            { call: { type: Match.is('CallExpression', 'NewExpression'), arguments: (values: readonly unknown[]) => values.includes(holder) } },
                            () => !node.params.some((param) => param.type === 'AssignmentPattern' || param.type === 'TSParameterProperty' || Predicate.isNotNullish(param.typeAnnotation)),
                        ),
                        Match.orElse(Function.constFalse),
                    );
                    const count = node.params.flatMap((param) =>
                        Match.value(param).pipe(
                            Match.when({ type: 'RestElement', argument: { type: 'ArrayPattern' } }, ({ argument }) => argument.elements),
                            Match.when({ type: 'Identifier', name: 'this' }, Array.empty),
                            Match.orElse(Array.of),
                        ),
                    ).length;
                    Option.match(
                        Option.liftPredicate(count, (held) => held > 3 && !fixed),
                        {
                            onNone: Function.constVoid,
                            onSome: (held) => {
                                context.report({ node, messageId: 'maxParams', data: { count: held } });
                            },
                        },
                    );
                },
            }),
        }),
        'max-nested-callbacks': defineRule({
            meta: { messages: { nestedCallbacks: 'Flatten the {{depth}} callbacks holding this one into one pipe or one generator, three at most.' } },
            create: (context) => {
                const outer = (node: ESTree.Node): ESTree.Node | null =>
                    Match.value(node.parent).pipe(
                        Match.when({ type: Match.is('ParenthesizedExpression', 'TSAsExpression', 'TSSatisfiesExpression', 'TSInstantiationExpression', 'TSNonNullExpression', 'TSTypeAssertion') }, outer),
                        Match.orElse((parent) => parent),
                    );
                const callback = (node: ESTree.Node) =>
                    Match.value({ node, call: outer(node) }).pipe(
                        Match.when({ node: { type: Match.is('FunctionExpression', 'ArrowFunctionExpression'), generator: false }, call: { type: 'CallExpression' } }, Function.constTrue),
                        Match.when({ node: { type: 'FunctionExpression', generator: true }, call: { type: 'CallExpression' } }, ({ call }) => outer(call)?.type === 'CallExpression'),
                        Match.orElse(Function.constFalse),
                    );
                return {
                    ':matches(FunctionExpression, ArrowFunctionExpression)': (node: ESTree.Function | ESTree.ArrowFunctionExpression) => {
                        Option.match(
                            Option.liftPredicate(
                                Array.unfold(
                                    Option.some(context.sourceCode.getScope(node)),
                                    Option.map((scope) => [scope, Option.fromNullishOr(scope.upper)] as const),
                                ).filter(({ type, block }) => type === 'function' && callback(block)).length,
                                (depth) => depth > 3 && callback(node),
                            ),
                            {
                                onNone: Function.constVoid,
                                onSome: (depth) => {
                                    context.report({ node, messageId: 'nestedCallbacks', data: { depth: depth - 1 } });
                                },
                            },
                        );
                    },
                };
            },
        }),
        'no-aliased-binding': defineRule({
            meta: {
                messages: {
                    aliasedImport: 'Avoid renaming `{{imported}}` to `{{local}}`; import the original name directly.',
                    aliasedExport: 'Avoid renaming `{{local}}` to `{{exported}}` on export; declare the symbol with its exported name directly.',
                    aliasedField: 'Avoid renaming field `{{key}}` to `{{local}}`; bind it as `{{key}}`, or read it from its object.',
                    discardedField: 'Drop `{{key}}` through `Struct.omit` in place of binding it to an unread `{{local}}` beside a rest element.',
                },
            },
            create: (context) => ({
                ImportDeclaration: ({ specifiers }) => {
                    specifiers
                        .filter((specifier) => specifier.type === 'ImportSpecifier')
                        .filter(({ imported, local }) => bindable(nameOf(imported)) && nameOf(imported) !== local.name)
                        .forEach((node) => {
                            context.report({ node, messageId: 'aliasedImport', data: { imported: nameOf(node.imported), local: node.local.name } });
                        });
                },
                ExportNamedDeclaration: ({ specifiers }) => {
                    specifiers
                        .filter(({ local, exported }) => bindable(nameOf(exported)) && nameOf(local) !== nameOf(exported))
                        .forEach((node) => {
                            context.report({ node, messageId: 'aliasedExport', data: { local: nameOf(node.local), exported: nameOf(node.exported) } });
                        });
                },
                'ObjectPattern > Property[computed=false][shorthand=false]': (node: ESTree.BindingProperty | ESTree.AssignmentTargetPropertyProperty) => {
                    Option.all({
                        key: Option.filter(keyOf(node.key), bindable),
                        local: Match.value(node.value).pipe(
                            Match.when({ type: 'Identifier' }, ({ name }) => Option.some(name)),
                            Match.when({ type: 'AssignmentPattern', left: { type: 'Identifier' } }, ({ left }) => Option.some(left.name)),
                            Match.orElse(() => Option.none()),
                        ),
                    }).pipe(
                        Option.filter(({ key, local }) => local !== key),
                        Option.match({
                            onNone: Function.constVoid,
                            onSome: ({ key, local }) => {
                                const discarded = node.parent.type === 'ObjectPattern' && node.parent.properties.some(({ type }) => type === 'RestElement') && Option.exists(Option.fromNullishOr(context.sourceCode.getScope(node).set.get(local)), ({ references }) => references.every((reference) => !reference.isRead()));
                                context.report({ node, messageId: discarded ? 'discardedField' : 'aliasedField', data: { key, local } });
                            },
                        }),
                    );
                },
            }),
        }),
        'no-else': defineRule({
            meta: { messages: { noElse: 'Replace the `else` branch with an expression: a `Match` or union fold, an `Option` or `Result` combinator, or a record keyed by case.' } },
            create: (context) => ({
                'IfStatement[alternate]': ({ alternate }: ESTree.IfStatement) => {
                    Option.match(Option.fromNullishOr(alternate), {
                        onNone: Function.constVoid,
                        onSome: (node) => {
                            context.report({ node, messageId: 'noElse' });
                        },
                    });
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
        'no-forwarded-member': defineRule({
            meta: {
                messages: {
                    renamed: 'Declare `{{key}}` in place, or name its declaration `{{key}}`, in place of exporting `{{value}}` under a second name.',
                    reexported: 'Import `{{value}}` from its own module where it is read, in place of re-exporting it as `{{key}}`.',
                    forwarded: 'Read `{{value}}` from its owner, in place of forwarding it as `{{key}}`.',
                },
            },
            create: (context) => {
                const resolve = (identifier: ESTree.IdentifierReference) => Option.filter(Option.fromNullishOr(context.sourceCode.getScope(identifier).references.find((reference) => reference.identifier === identifier)?.resolved), ({ scope, defs }) => defs.length > 0 && ['module', 'global'].includes(scope.type));
                const rootOf = (node: ESTree.Expression): Option.Option<ESTree.IdentifierReference> =>
                    Match.value(node).pipe(
                        Match.when({ type: 'Identifier' }, Option.some<ESTree.IdentifierReference>),
                        Match.when({ type: 'MemberExpression', computed: false }, ({ object }) => rootOf(object)),
                        Match.orElse(() => Option.none()),
                    );
                const unwrap = (node: ESTree.Node): ESTree.Node => (node.type === 'TSAsExpression' || node.type === 'TSSatisfiesExpression' ? unwrap(node.expression) : node);
                const keysOf = (holder: ESTree.Node): readonly string[] =>
                    Match.value(unwrap(holder)).pipe(
                        Match.when({ type: 'ObjectExpression' }, ({ properties }) => properties.flatMap((property) => (property.type === 'Property' && !property.computed ? Option.toArray(keyOf(property.key)) : []))),
                        Match.when({ type: Match.is('ClassDeclaration', 'ClassExpression') }, ({ body }) => body.body.flatMap((element) => (element.type === 'PropertyDefinition' && element.static && !element.computed ? Option.toArray(keyOf(element.key)) : []))),
                        Match.orElse(() => []),
                    );
                const siblings = (holder: ESTree.Node): readonly ESTree.Node[] =>
                    Match.value(holder.parent).pipe(
                        Match.when({ type: Match.is('TSAsExpression', 'TSSatisfiesExpression') }, siblings),
                        Match.when({ type: 'Property', parent: { type: 'ObjectExpression' } }, ({ parent: { properties } }) => properties.flatMap((property) => (property.type === 'Property' && unwrap(property.value) !== unwrap(holder) ? [property.value] : []))),
                        Match.when({ type: Match.is('Program', 'ExportNamedDeclaration') }, () =>
                            context.sourceCode.ast.body.flatMap((statement) => (statement.type === 'ExportNamedDeclaration' ? Option.toArray(Option.fromNullishOr(statement.declaration)) : [statement])).filter((statement) => statement.type === 'ClassDeclaration' && statement !== holder),
                        ),
                        Match.orElse(() => []),
                    );
                const consumed = (holder: ESTree.Node): boolean =>
                    Match.value(holder.parent).pipe(
                        Match.when({ type: Match.is('TSAsExpression', 'TSSatisfiesExpression') }, consumed),
                        Match.when({ type: 'VariableDeclarator' }, (declarator) =>
                            context.sourceCode.getDeclaredVariables(declarator).some(({ references }) => references.some(({ identifier }) => identifier.parent.type === 'SpreadElement' || (identifier.parent.type === 'CallExpression' && identifier.parent.callee !== identifier))),
                        ),
                        Match.orElse(Function.constFalse),
                    );
                const program = context.sourceCode.getScope(context.sourceCode.ast);
                const bound = (key: string) =>
                    [program, ...Array.fromNullishOr(program.upper), ...program.childScopes]
                        .filter(({ type }) => type === 'module' || type === 'global')
                        .some(({ type, set }) => Option.exists(Option.fromNullishOr(set.get(key)), ({ defs }) => type === 'global' || defs.some((definition) => definition.type === 'ImportBinding')));
                const kind = ({ key, value, level, shorthand }: { readonly key: string; readonly value: ESTree.Expression; readonly level: number; readonly shorthand: boolean }) =>
                    rootOf(value).pipe(
                        Option.flatMap(resolve),
                        Option.flatMap(({ defs }) =>
                            Match.value({ type: value.type, named: value.type === 'Identifier' && value.name === key, imported: defs.some(({ type }) => type === 'ImportBinding'), last: value.type === 'MemberExpression' && !value.computed && value.property.name === key }).pipe(
                                Match.when({ type: 'Identifier', imported: true, named: false }, () => Option.some('reexported' as const)),
                                Match.when({ type: 'Identifier', imported: true }, () => Option.liftPredicate('reexported' as const, () => shorthand)),
                                Match.when({ type: 'Identifier', named: false }, () => Option.liftPredicate('renamed' as const, () => !bound(key))),
                                Match.when({ type: 'MemberExpression', last: true }, () => Option.liftPredicate('forwarded' as const, () => level === 0)),
                                Match.orElse(() => Option.none()),
                            ),
                        ),
                    );
                const report = (node: ESTree.ObjectProperty | ESTree.PropertyDefinition) => {
                    Option.all({
                        key: Option.filter(keyOf(node.key), isIdentifierName),
                        value: Option.fromNullishOr(node.value),
                        holder: Option.filter(Option.fromNullishOr(node.type === 'Property' ? node.parent : node.parent.parent), (holder) => !consumed(holder) && !keysOf(holder).some(Predicate.not(isIdentifierName))),
                    }).pipe(
                        Option.bind('level', ({ holder }) => holderDepth(context.sourceCode, holder)),
                        Option.bind('messageId', ({ key, value, level }) => kind({ key, value, level, shorthand: node.type !== 'Property' || node.shorthand })),
                        Option.filter(({ messageId, key, holder }) => messageId === 'forwarded' || !siblings(holder).some((sibling) => keysOf(sibling).includes(key))),
                        Option.match({
                            onNone: Function.constVoid,
                            onSome: ({ messageId, key, value }) => {
                                context.report({ node, messageId, data: { key, value: context.sourceCode.getText(value) } });
                            },
                        }),
                    );
                };
                return {
                    'ObjectExpression > Property[kind="init"][method=false][computed=false]': report,
                    'ClassBody > PropertyDefinition[static=true][computed=false]': report,
                };
            },
        }),
        'no-let': defineRule({
            meta: { messages: { noLet: 'Bind each value with `const` from one expression; state threaded across statements becomes a fold, `Array.mapAccum`, or a `Ref`.' } },
            create: (context) => ({
                'VariableDeclaration[kind="let"]': (node) => {
                    context.report({ node, messageId: 'noLet' });
                },
            }),
        }),
        'no-loop': defineRule({
            meta: { messages: { noLoop: 'Replace the loop with a traversal: an `Array` or `Iterator` member, `Array.mapAccum`, `Effect.forEach`, or a `Stream`.' } },
            create: (context) => ({
                ':matches(ForStatement, ForInStatement, ForOfStatement, WhileStatement, DoWhileStatement)': (node) => {
                    context.report({ node, messageId: 'noLoop' });
                },
            }),
        }),
        'no-package-json-import': defineRule({
            meta: { messages: { disallowed: 'Build helpers read the project manifest from the directory they take instead of importing package.json directly.' } },
            create: (context) => ({
                ':matches(ImportDeclaration, ExportNamedDeclaration, ImportExpression) > Literal.source[value=/^(?:[^?#]*\\x2F)?package\\.json(?:[?#]|$)/]': (node) => {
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
        'no-single-use-declaration': defineRule({
            meta: { messages: { singleUse: '`{{name}}` is read once; move its body, type, or value into its reader.' } },
            create: (context) => {
                const named = importsOf(context.sourceCode);
                const candidate = (node: ESTree.Expression): boolean =>
                    Match.value(node).pipe(
                        Match.discriminators('type')({
                            Literal: ({ value }) => Predicate.isString(value) || Predicate.isNumber(value) || Predicate.isBoolean(value) || Predicate.isBigInt(value),
                            TemplateLiteral: ({ expressions }) => Array.isReadonlyArrayEmpty(expressions),
                            UnaryExpression: ({ operator, argument }) => operator === '-' && argument.type === 'Literal' && Predicate.isNumber(argument.value),
                            TSAsExpression: ({ expression, typeAnnotation }) => typeAnnotation.type === 'TSTypeReference' && typeAnnotation.typeName.type === 'Identifier' && typeAnnotation.typeName.name === 'const' && candidate(expression),
                            ArrowFunctionExpression: Predicate.not(generic),
                            FunctionExpression: Predicate.not(generic),
                            CallExpression: ({ callee, arguments: [body] }) =>
                                body?.type === 'FunctionExpression' &&
                                !generic(body) &&
                                Match.value(callee.type === 'CallExpression' ? callee.callee : callee).pipe(
                                    Match.when({ type: 'MemberExpression', computed: false }, ({ object, property }) => ['fn', 'fnUntraced'].includes(property.name) && named(object, ['effect'], ['Effect'])),
                                    Match.orElse(Function.constFalse),
                                ),
                        }),
                        Match.orElse(Function.constFalse),
                    );
                const report = (node: ESTree.Node) => {
                    context.sourceCode
                        .getDeclaredVariables(node)
                        .filter((variable) => variable.scope.type === 'module' && variable.defs.length === 1 && !isExported(variable))
                        .filter(({ references }) =>
                            Array.matchLeft(
                                references.filter(({ init }) => !init),
                                {
                                    onEmpty: Function.constFalse,
                                    onNonEmpty: ({ identifier }, rest) => rest.length === 0 && (identifier.range[0] < node.range[0] || identifier.range[0] >= node.range[1]) && Option.isNone(holderDepth(context.sourceCode, identifier)),
                                },
                            ),
                        )
                        .forEach(({ name, identifiers: [identifier] }) => {
                            context.report({ node: identifier ?? node, messageId: 'singleUse', data: { name } });
                        });
                };
                return {
                    'Program > FunctionDeclaration': (node: ESTree.Function) => {
                        Option.match(Option.liftPredicate(node, Predicate.not(generic)), { onNone: Function.constVoid, onSome: report });
                    },
                    'Program > TSTypeAliasDeclaration': report,
                    'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration) => {
                        Option.match(
                            Option.liftPredicate(node, () => !context.sourceCode.getTokens(node.body).some(({ value }) => value === 'this')),
                            { onNone: Function.constVoid, onSome: report },
                        );
                    },
                    'Program > VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator) => {
                        Option.fromNullishOr(node.init).pipe(Option.filter(candidate), Option.match({ onNone: Function.constVoid, onSome: () => report(node) }));
                    },
                };
            },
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
                const named = importsOf(context.sourceCode);
                const fromSchema = (node: ESTree.Node, members: readonly string[]) => named(node, ['effect/Schema'], members) || (node.type === 'MemberExpression' && !node.computed && members.includes(node.property.name) && named(node.object, ['effect'], ['Schema']));
                const isStep = (node: ESTree.Node): boolean => node.type === 'CallExpression' && fromSchema(node.callee, STRUCT_STEPS);
                const isStruct = (node: ESTree.Node): boolean =>
                    node.type === 'CallExpression' &&
                    (fromSchema(node.callee, STRUCT_CONSTRUCTORS) ||
                        (named(node.callee, ['effect', 'effect/Function'], ['pipe']) && Array.matchLeft(node.arguments, { onEmpty: Function.constFalse, onNonEmpty: (schema, steps) => isStruct(schema) && steps.every(isStep) })) ||
                        (node.callee.type === 'MemberExpression' && !node.callee.computed && [...STRUCT_STEPS, 'pipe'].includes(node.callee.property.name) && isStruct(node.callee.object) && (node.callee.property.name !== 'pipe' || node.arguments.every(isStep))));
                const isPlain = (node: ESTree.Node | null) => node !== null && isStruct(node) && !Array.window(context.sourceCode.getTokens(node), 2).some(([token, next]) => token.value === 'suspend' && ['(', '<'].includes(next.value));
                const constant = Match.type<ESTree.VariableDeclarator>().pipe(
                    Match.when({ id: { type: 'Identifier' }, init: isPlain }, ({ id }) => [id.name]),
                    Match.orElse(Array.empty<string>),
                );
                const member = Match.type<{ readonly owner: string; readonly element: ESTree.ClassElement }>().pipe(
                    Match.when({ element: { type: 'PropertyDefinition', static: true, computed: false, key: { type: 'Identifier' }, value: isPlain } }, ({ owner, element }) => [`${owner}.${element.key.name}`]),
                    Match.orElse(Array.empty<string>),
                );
                const structs = new Set(
                    context.sourceCode.ast.body.flatMap((statement) =>
                        Match.value(statement.type === 'ExportNamedDeclaration' ? statement.declaration : statement).pipe(
                            Match.when({ type: 'VariableDeclaration', kind: 'const' }, ({ declarations }) => declarations.flatMap(constant)),
                            Match.when({ type: 'ClassDeclaration', id: { type: 'Identifier' } }, ({ id, body }) => body.body.map((element) => ({ owner: id.name, element })).flatMap(member)),
                            Match.orElse(Array.empty<string>),
                        ),
                    ),
                );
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
