import { readFileSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { isSea } from 'node:sea';
import { getTouchingPropertyName, isParameterDeclaration, isPropertyAccessExpression, isSetAccessorDeclaration } from '@typescript/native/ast';
import { createFileSystemLayer, createFileSystemWithLib, serverFS } from '@typescript/native/fs';
import { API, type Checker, type Diagnostic, DiagnosticCategory, ModuleKind, ModuleResolutionKind, type Project, SymbolFlags, type Symbol, type Type, TypeFlags, TypeFormatFlags } from '@typescript/native/sync';
import { Array, Context, Effect, Filter, Function, Layer, Option, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Declaration } from '#/declaration';
import { DeclarationCatalog } from '#/declaration-catalog';
import type { ObjectModel } from '#/model';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPT = '/script.ts';

// --- [TYPES] ---------------------------------------------------------------------------

const Sources = Schema.Struct({ root: Schema.String, lib: Schema.Array(Schema.String), types: Schema.optional(Schema.Array(Schema.String)), ...Struct.Record(['preamble', 'enumeration'], Schema.optional(Schema.String)) });

class TypeScriptDeclarations extends Context.Service<TypeScriptDeclarations>()('@rasm/object-model/typescript-declarations.node/TypeScriptDeclarations', {
    make: Effect.fnUntraced(function* ({ modules, compiler }: { readonly modules: string; readonly compiler?: { readonly executable: string; readonly library: string } | undefined }) {
        const folder = resolve(modules);
        const symlinks = { '/node_modules': { target: folder, host: true } };
        const statOf = (path: string) => statSync(path, { throwIfNoEntry: false });
        const { libraries, reads } =
            compiler === undefined
                ? { libraries: { symlinks }, reads: Struct.Record(['directoryExists', 'fileExists', 'readFile'], serverFS.useOS) }
                : {
                      libraries: { defaultLibraryPath: dirname(compiler.executable), symlinks: { ...symlinks, [dirname(compiler.executable)]: { target: compiler.library, host: true } } },
                      reads: { directoryExists: (path: string) => statOf(path)?.isDirectory() ?? false, fileExists: (path: string) => statOf(path)?.isFile() ?? false, readFile: UndefinedOr.liftThrowable((path: string) => readFileSync(path, 'utf-8')) },
                  };
        const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: '/', fs: { ...reads, getAccessibleEntries: serverFS.error, realpath: serverFS.identity, stat: serverFS.fakeStat, writeFile: serverFS.error, removeFile: serverFS.error }, tsserverPath: compiler?.executable })));
        return {
            load: ({ root, lib, types = [], preamble = '', enumeration }: typeof Sources.Type) =>
                Effect.sync(() => {
                    const snapshot = api.createSnapshot({
                        fileSystem: createFileSystemWithLib([[SCRIPT, formatScript(preamble, '')]], libraries),
                        createPrograms: [{ rootFiles: [SCRIPT], compilerOptions: { module: ModuleKind.ESNext, moduleResolution: ModuleResolutionKind.Bundler, strict: false, skipLibCheck: true, noEmit: true, lib: [...lib], types: [...types] } }],
                    });
                    const project = snapshot.operation.createdPrograms[0].getProject();
                    const lineOffset = preamble.split('\n').length - 1;
                    const declarationsOf = Function.memoize((typings: Project) => readDeclarations(typings, resolve(folder, root), enumeration));
                    const check = (code: string) =>
                        Effect.sync(() => {
                            using next = snapshot.update({ fileSystem: createFileSystemLayer([[SCRIPT, formatScript(preamble, code)]]), fileNotifications: { changed: [SCRIPT] }, ensurePrograms: true });
                            const { checker, program } = UndefinedOr.getOrThrow(next.getProject(project.id));
                            const file = UndefinedOr.getOrThrow(program.getSourceFile(SCRIPT));
                            const report = ({ pos, startPosition, code: number, text, reportsDeprecated }: Diagnostic) => {
                                const name = getTouchingPropertyName(file, pos);
                                const receiver = isPropertyAccessExpression(name.parent) ? checker.getTypeAtLocation(name.parent.expression) : undefined;
                                const member = reportsDeprecated === true ? checker.getSymbolAtLocation(name) : undefined;
                                const advice = member === undefined ? Option.none() : findTag(checker, member, 'deprecated');
                                return {
                                    code: number,
                                    text: [text, ...Option.toArray(advice)].join(' '),
                                    line: Option.map(Option.fromUndefinedOr(startPosition), ({ line }) => line - lineOffset),
                                    typeName: Option.fromUndefinedOr(receiver && declarationsOf(project).ownerOf(receiver, receiver.getAliasSymbol() ?? receiver.getSymbol())),
                                };
                            };
                            return {
                                errors: [...program.getSyntacticDiagnostics(SCRIPT), ...program.getSemanticDiagnostics(SCRIPT)].filter(({ category }) => Object.is(category, DiagnosticCategory.Error)).map(report),
                                deprecated: program
                                    .getSuggestionDiagnostics(SCRIPT)
                                    .filter(({ reportsDeprecated }) => reportsDeprecated)
                                    .map(report),
                            };
                        });
                    return Object.assign(new DeclarationCatalog(() => declarationsOf(project)), { model: () => declarationsOf(project).model(), check });
                }).pipe(Effect.withSpan('TypeScriptDeclarations.load')),
        };
    }),
}) {
    static readonly Sources = Sources;

    static readonly layer = (options: Parameters<typeof TypeScriptDeclarations.make>[0]) => Layer.effect(TypeScriptDeclarations, TypeScriptDeclarations.make(options));
    static readonly layerBundled = (directory: string) => TypeScriptDeclarations.layer({ modules: join(directory, 'node_modules'), compiler: isSea() ? { executable: join(dirname(process.execPath), 'tsc'), library: join(directory, 'typescript') } : undefined });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const has = (symbol: Symbol, flags: SymbolFlags) => (symbol.flags & flags) !== 0;
const findTag = (checker: Checker, symbol: Symbol, ...names: readonly string[]) => Array.findFirst(symbol.getJsDocTags(checker), ({ name, text }) => Option.filter(Option.fromUndefinedOr(text), (value) => names.includes(name) && String.isNonEmpty(value)));
const decodeRange = Schema.decodeUnknownOption(Schema.TemplateLiteralParser([Schema.String, '(Range: ', Schema.Finite, ' to ', Schema.Finite, ')', Schema.String]));
const formatScript = (preamble: string, program: string) => `${preamble}\n${program}\nexport {};\n`;

const readDeclarations = ({ checker, program }: Project, root: string, enumeration?: string) => {
    // --- [SYMBOLS]

    const files = program.getSourceFileNames().filter((name) => name === root || name.startsWith(`${root}/`));
    const packageFiles: ReadonlySet<string> = new Set(files.map((file) => program.getCanonicalFileName(file)));
    const walk = (symbol: Symbol): readonly Symbol[] =>
        checker.getExportsOfModule(symbol).flatMap((each) => (has(each, SymbolFlags.Alias) ? [checker.getAliasedSymbol(each)] : [each, ...(has(each, SymbolFlags.Module) && !has(each, SymbolFlags.Variable | SymbolFlags.Class | SymbolFlags.Function | SymbolFlags.Enum) ? walk(each) : [])]));
    const exportedSymbols = Record.fromIterableBy(
        [
            ...checker.getSymbolsInScope({ document: SCRIPT, position: 0 }, SymbolFlags.Type | SymbolFlags.Value).filter(({ declarations }) => declarations.some(({ path }) => packageFiles.has(path))),
            ...(Array.isReadonlyArrayNonEmpty(files) ? checker.getSymbolOfSourceFile(files) : []).filter(Predicate.isNotUndefined).flatMap(walk),
        ],
        Struct.get('name'),
    );
    const base = Option.fromUndefinedOr(enumeration).pipe(
        Option.flatMap((name) => Record.get(exportedSymbols, name)),
        Option.map((symbol) => checker.getTypeOfSymbol(symbol)),
    );
    const inheritedNames = new Set(Option.match(base, { onNone: () => [], onSome: (type) => type.getProperties().map(Struct.get('name')) }));
    const [enumerations, others] = Record.partition(
        exportedSymbols,
        Filter.fromPredicate((symbol) => has(symbol, SymbolFlags.Enum) || (has(symbol, SymbolFlags.Variable) && Option.exists(base, (type) => checker.isTypeAssignableTo(checker.getTypeOfSymbol(symbol), type)))),
    );
    const constructors = new Set(
        Record.values(others).flatMap((symbol) => {
            const constructor = has(symbol, SymbolFlags.Interface) && has(symbol, SymbolFlags.Variable) ? checker.getTypeOfSymbol(symbol).getSymbol()?.name : undefined;
            return constructor === undefined || constructor === symbol.name ? [] : [constructor];
        }),
    );
    const classes = Record.filterMap(others, (symbol) => {
        const instance = has(symbol, SymbolFlags.Class | SymbolFlags.Interface | SymbolFlags.TypeAlias) && !constructors.has(symbol.name) ? checker.getDeclaredTypeOfSymbol(symbol) : undefined;
        return instance !== undefined && Array.isReadonlyArrayNonEmpty(instance.getProperties()) && !(instance.getBaseTypes() ?? []).some((parent) => Record.has(enumerations, parent.getSymbol()?.name ?? '')) ? Result.succeed({ symbol, instance }) : Result.failVoid;
    });

    // --- [MEMBERS]

    const memberTypes = (symbols: readonly Symbol[]) => {
        const stringKeyed = symbols.filter(({ name }) => !name.startsWith('__@'));
        return Array.isReadonlyArrayNonEmpty(stringKeyed) ? Array.zip(stringKeyed, checker.getTypeOfSymbol(stringKeyed)) : [];
    };
    const instanceMembers = Function.memoize((instance: Type) => memberTypes(instance.getProperties()));
    const enumerators = (symbol: Symbol) =>
        has(symbol, SymbolFlags.Namespace)
            ? checker.getExportsOfModule(symbol)
            : checker
                  .getTypeOfSymbol(symbol)
                  .getProperties()
                  .filter(({ name }) => !inheritedNames.has(name));
    const format = (type: Type) => checker.typeToString(type, undefined, TypeFormatFlags.NoTruncation);
    const isPromise = (type: Type) => (checker.getAwaitedType(type)?.id ?? type.id) !== type.id;
    const describe = (symbol: Symbol) => ({ name: symbol.name, description: Option.liftPredicate(symbol.getDocumentationComment(checker), String.isNonEmpty) });
    const annotate = (symbol: Symbol) => {
        const documentation = describe(symbol);
        const range = Option.flatMap(documentation.description, decodeRange);
        return { ...documentation, minimum: Option.map(range, (parsed) => parsed[2]), maximum: Option.map(range, (parsed) => parsed[4]) };
    };
    const versionOf = (symbol: Symbol) => findTag(checker, symbol, 'minVersion', 'since');
    const ownerOf = (type: Type, symbol = type.getSymbol()): string | undefined => {
        const owner = symbol !== undefined && has(symbol, SymbolFlags.EnumMember) ? symbol.getParent() : symbol;
        return owner !== undefined && (Record.has(classes, owner.name) || Record.has(enumerations, owner.name)) ? owner.name : (type.getBaseTypes() ?? []).map((parent) => ownerOf(parent)).find(Predicate.isNotUndefined);
    };
    const ownersOf = (types: readonly Type[]): readonly string[] => {
        const constituents = types.flatMap((type) => (type.isUnionType() ? type.getTypes() : [type]));
        return constituents.some(({ flags }) => (flags & TypeFlags.StringLike) !== 0) ? [] : Array.dedupe(Array.flatMapNullishOr(constituents, (type) => ownerOf(type)));
    };
    const modelField = (member: Symbol, type: Type) => {
        const acceptedType = has(member, SymbolFlags.SetAccessor) ? Array.flatMapNullishOr(member.declarations, (handle) => handle.resolve()).find(isSetAccessorDeclaration)?.parameters[0]?.type : undefined;
        const element = type.isTypeReference() && checker.isArrayType(type) ? checker.getTypeArguments(type)[0] : undefined;
        return {
            setter: checker.isReadonlySymbol(member) ? Option.none() : Option.some(ownersOf([acceptedType === undefined ? type : checker.getTypeFromTypeNode(acceptedType)])),
            collection: Option.flatMap(Option.fromUndefinedOr(type.getSymbol()), (owner) => findTag(checker, owner, 'collection')),
            array: Option.liftPredicate(ownersOf(Array.fromNullishOr(element)), Array.isReadonlyArrayNonEmpty),
        };
    };
    const modelMethod = (type: Type) =>
        Iterator.zip(
            type.getCallSignatures().map((signature) => memberTypes(signature.getParameters())),
            { mode: 'longest' },
        )
            .map((column) => ownersOf(Array.flatMapNullishOr(column, (each) => each?.[1])))
            .toArray();

    // --- [CATALOG]

    return {
        ownerOf,
        classes: Record.map(classes, ({ symbol, instance }) => () => {
            const constructor = has(symbol, SymbolFlags.Class | SymbolFlags.Variable) ? checker.getTypeOfSymbol(symbol) : undefined;
            const members = [...(constructor?.id === instance.id ? [] : instanceMembers(instance).map((member) => [...member, false] as const)), ...memberTypes((constructor?.getProperties() ?? []).filter(({ name }) => name !== 'prototype')).map((member) => [...member, true] as const)].map(
                ([member, type, isStatic]) => ({ member, type, signatures: has(member, SymbolFlags.Method) ? type.getCallSignatures() : [], memberFields: { ...annotate(member), version: versionOf(member), static: isStatic } }),
            );
            return Declaration.cases.Class.make({
                ...describe(symbol),
                version: versionOf(symbol),
                parents: (instance.getBaseTypes() ?? []).map(format),
                constructible: Array.isReadonlyArrayNonEmpty(constructor?.getConstructSignatures() ?? []),
                fields: members
                    .filter(({ signatures }) => Array.isReadonlyArrayEmpty(signatures))
                    .map(({ member, type, memberFields }) => Declaration.Field.make({ ...memberFields, type: Option.some(format(type)), async: isPromise(type), readonly: checker.isReadonlySymbol(member), optional: has(member, SymbolFlags.Optional) })),
                methods: members.flatMap(({ signatures, memberFields }) =>
                    signatures.map((signature) => {
                        const returnType = signature.getReturnType();
                        const parameters = memberTypes(signature.getParameters()).map(([parameter, type]) => {
                            const node = parameter.valueDeclaration?.resolve();
                            return Declaration.Parameter.make({ ...annotate(parameter), type: Option.some(format(type)), optional: node !== undefined && isParameterDeclaration(node) && (node.questionToken ?? node.initializer ?? node.dotDotDotToken) !== undefined });
                        });
                        return Declaration.Method.make({ ...memberFields, type: Option.some(format(returnType)), async: isPromise(returnType), parameters });
                    }),
                ),
            });
        }),
        enumerations: Record.map(enumerations, (symbol) => () => {
            const values = enumerators(symbol).map((member) => {
                const node = member.valueDeclaration?.resolve();
                return { ...describe(member), value: Option.fromUndefinedOr(node && checker.getConstantValue(node)) };
            });
            return Declaration.cases.Enumeration.make({ ...describe(symbol), version: versionOf(symbol), members: values });
        }),
        model: (): typeof ObjectModel.Type => {
            const members = Record.map(classes, ({ instance }) =>
                Array.partition(
                    instanceMembers(instance),
                    Filter.fromPredicate(([member]) => has(member, SymbolFlags.Method)),
                ),
            );
            return {
                fields: Record.map(members, ([, fields]) => Record.fromIterableWith(fields, ([member, type]) => [member.name, modelField(member, type)])),
                methods: Record.map(members, ([methods]) => Record.fromIterableWith(methods, ([member, type]) => [member.name, modelMethod(type)])),
                enumerations: Record.map(enumerations, (symbol) => enumerators(symbol).map(Struct.get('name'))),
            };
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypeScriptDeclarations };
