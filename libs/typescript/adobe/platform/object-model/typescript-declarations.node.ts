import { readFileSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { isSea } from 'node:sea';
import { getTouchingPropertyName, isParameterDeclaration, isPropertyAccessExpression, isSetAccessorDeclaration, isTypeAliasDeclaration } from '@typescript/native/ast';
import { type CreateFileSystemWithLibOptions, createFileSystemLayer, createFileSystemWithLib, type FileSystemCallbacks, serverFS } from '@typescript/native/fs';
import { API, type Checker, DiagnosticCategory, ModuleKind, ModuleResolutionKind, type Project, SymbolFlags, type Symbol, type Type, TypeFlags, TypeFormatFlags } from '@typescript/native/sync';
import { Array, Context, Effect, Filter, Layer, Option, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Declaration } from '#/declaration';
import { DeclarationCatalog } from '#/declaration-catalog';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPT = '/script.ts';

// --- [TYPES] ---------------------------------------------------------------------------

const Range = Schema.TemplateLiteralParser([Schema.String, '(Range: ', Schema.Finite, ' to ', Schema.Finite, ')', Schema.String]);

class DeclarationReader {
    readonly #checker: Checker;
    readonly #classes: Record.ReadonlyRecord<string, Symbol>;
    readonly #enumerations: Record.ReadonlyRecord<string, Symbol>;
    readonly #baseNames: ReadonlySet<string>;

    constructor({ checker, program }: Project, files: readonly string[], base: Option.Option<string>) {
        this.#checker = checker;
        const walkExports = (symbol: Symbol): readonly Symbol[] =>
            checker.getExportsOfModule(symbol).flatMap((each) => (hasFlag(each, SymbolFlags.Alias) ? [checker.getAliasedSymbol(each)] : [each, ...(hasFlag(each, SymbolFlags.Module) && !hasFlag(each, SymbolFlags.Variable | SymbolFlags.Class | SymbolFlags.Function | SymbolFlags.Enum) ? walkExports(each) : [])]));
        const owned: ReadonlySet<string> = new Set(files.map((file) => program.getCanonicalFileName(file)));
        const globals = checker.getSymbolsInScope({ document: SCRIPT, position: 0 }, SymbolFlags.Type | SymbolFlags.Value).filter(({ declarations }) => declarations.some(({ path }) => owned.has(path)));
        const exported = (Array.isReadonlyArrayNonEmpty(files) ? checker.getSymbolOfSourceFile(files) : []).filter(Predicate.isNotUndefined).flatMap(walkExports);
        const table = Record.fromIterableBy([...globals, ...exported], Struct.get('name'));
        const enumeration = Option.flatMap(base, (name) => Record.get(table, name)).pipe(Option.map((symbol) => checker.getTypeOfSymbol(symbol)));
        const [enumerations, others] = Record.partition(
            table,
            Filter.fromPredicate((symbol) => hasFlag(symbol, SymbolFlags.Enum) || (hasFlag(symbol, SymbolFlags.Variable) && Option.exists(enumeration, (type) => checker.isTypeAssignableTo(checker.getTypeOfSymbol(symbol), type)))),
        );
        const constructors = new Set(
            Record.values(others)
                .filter((symbol) => hasFlag(symbol, SymbolFlags.Interface) && hasFlag(symbol, SymbolFlags.Variable))
                .flatMap((symbol) => Array.fromNullishOr(checker.getTypeOfSymbol(symbol).getSymbol()?.name).filter((name) => name !== symbol.name)),
        );
        this.#enumerations = enumerations;
        this.#classes = Record.filter(others, (symbol) =>
            Option.liftPredicate(symbol, (candidate) => hasFlag(candidate, SymbolFlags.Class | SymbolFlags.Interface | SymbolFlags.TypeAlias) && !constructors.has(candidate.name)).pipe(
                Option.map((candidate) => checker.getDeclaredTypeOfSymbol(candidate)),
                Option.exists((declared) => Array.isReadonlyArrayNonEmpty(declared.getProperties()) && (Record.isEmptyReadonlyRecord(enumerations) || (declared.getBaseTypes() ?? []).every((parent) => !Record.has(enumerations, parent.getSymbol()?.name ?? '')))),
            ),
        );
        this.#baseNames = new Set(Option.match(enumeration, { onNone: () => [], onSome: (type) => type.getProperties().values().map(Struct.get('name')) }));
    }

    declarations() {
        return {
            classes: Record.map(this.#classes, (symbol) => () => {
                const declaredType = this.#checker.getDeclaredTypeOfSymbol(symbol);
                const constructor = hasFlag(symbol, SymbolFlags.Class | SymbolFlags.Variable) ? this.#checker.getTypeOfSymbol(symbol) : undefined;
                const own = constructor?.id === declaredType.id ? { fields: [], methods: [] } : this.#members(declaredType, false);
                const statics = constructor === undefined ? { fields: [], methods: [] } : this.#members(constructor, true);
                return Declaration.cases.Class.make({
                    ...this.#tags(symbol),
                    parents: (declaredType.getBaseTypes() ?? []).map((parent) => this.#formatType(parent)),
                    constructible: constructor !== undefined && Array.isReadonlyArrayNonEmpty(constructor.getConstructSignatures()),
                    fields: [...own.fields, ...statics.fields],
                    methods: [...own.methods, ...statics.methods],
                });
            }),
            enumerations: Record.map(
                this.#enumerations,
                (symbol) => () =>
                    Declaration.cases.Enumeration.make({
                        ...this.#tags(symbol),
                        members: this.#enumerators(symbol).map((each) => {
                            const node = each.valueDeclaration?.resolve();
                            return { name: each.name, description: this.#description(each), value: Option.fromUndefinedOr(node === undefined ? undefined : this.#checker.getConstantValue(node)) };
                        }),
                    }),
            ),
        };
    }

    model() {
        return {
            classes: Record.map(this.#classes, (symbol) => {
                const properties = this.#checker.getDeclaredTypeOfSymbol(symbol).getProperties();
                const [fields, methods] = Array.partition(
                    Array.zip(properties, this.#checker.getTypeOfSymbol(properties)),
                    Filter.fromPredicate(([property]) => !hasFlag(property, SymbolFlags.Method)),
                );
                return {
                    fields: Record.fromIterableWith(fields, ([property, type]) => {
                        const settable = !this.#checker.isReadonlySymbol(property);
                        const setter = Option.fromUndefinedOr(
                            property.declarations
                                .values()
                                .map((handle) => handle.resolve())
                                .filter(Predicate.isNotUndefined)
                                .find(isSetAccessorDeclaration)?.parameters[0]?.type,
                        );
                        return [
                            property.name,
                            {
                                settable,
                                collection: Option.flatMap(Option.fromUndefinedOr(type.getSymbol()), (owner) => this.#tag(owner, 'collection')),
                                array: type.isTypeReference() && this.#checker.isArrayType(type) ? Option.flatMapNullishOr(Array.head(this.#checker.getTypeArguments(type)), (argument) => this.#findOwner(argument)) : Option.none(),
                                classes: settable ? this.#listClasses([Option.match(setter, { onNone: () => type, onSome: (node) => this.#checker.getTypeFromTypeNode(node) })]) : [],
                            },
                        ];
                    }),
                    methods: Record.fromIterableWith(methods, ([property, type]) => [
                        property.name,
                        Iterator.zip(
                            type.getCallSignatures().map((signature) => {
                                const params = signature.getParameters();
                                return Array.isReadonlyArrayNonEmpty(params) ? this.#checker.getTypeOfSymbol(params) : [];
                            }),
                            { mode: 'longest' },
                        )
                            .map((column) => this.#listClasses(column.values().filter(Predicate.isNotUndefined)))
                            .toArray(),
                    ]),
                };
            }),
            enumerations: Record.map(this.#enumerations, (symbol) => this.#enumerators(symbol).map(Struct.get('name'))),
        };
    }

    #formatType(type: Type) {
        return this.#checker.typeToString(type, undefined, TypeFormatFlags.NoTruncation);
    }

    #isPromise(type: Type) {
        return (this.#checker.getAwaitedType(type)?.id ?? type.id) !== type.id;
    }

    #description(symbol: Symbol) {
        return Option.liftPredicate(symbol.getDocumentationComment(this.#checker), String.isNonEmpty);
    }

    #tag(symbol: Symbol, ...names: readonly string[]) {
        return Array.findFirst(symbol.getJsDocTags(this.#checker), ({ name, text }) => (names.includes(name) ? Option.filter(Option.fromUndefinedOr(text), String.isNonEmpty) : Option.none()));
    }

    #tags(symbol: Symbol) {
        return { name: symbol.name, description: this.#description(symbol), version: this.#tag(symbol, 'minVersion', 'since') };
    }

    #enumerators(symbol: Symbol) {
        return hasFlag(symbol, SymbolFlags.Namespace)
            ? this.#checker.getExportsOfModule(symbol)
            : this.#checker
                  .getTypeOfSymbol(symbol)
                  .getProperties()
                  .filter(({ name }) => !this.#baseNames.has(name));
    }

    #members(type: Type, statics: boolean) {
        const properties = statics ? type.getProperties().filter(({ name }) => name !== 'prototype') : type.getProperties();
        const typed = Array.isReadonlyArrayNonEmpty(properties) ? Array.zip(properties, this.#checker.getTypeOfSymbol(properties)) : [];
        const [fields, methods] = Array.partition(typed, ([symbol, value]) => {
            const tags = this.#tags(symbol);
            const signatures = hasFlag(symbol, SymbolFlags.Method) ? value.getCallSignatures() : [];
            return Array.isReadonlyArrayNonEmpty(signatures)
                ? Result.fail(signatures.map((signature) => [tags, signature] as const))
                : Result.succeed(Declaration.Field.make({ ...tags, ...readBounds(tags.description), type: Option.some(this.#formatType(value)), static: statics, async: this.#isPromise(value), readonly: this.#checker.isReadonlySymbol(symbol), optional: hasFlag(symbol, SymbolFlags.Optional) }));
        });
        return {
            fields,
            methods: Array.flatten(methods).map(([tags, signature]) => {
                const returns = signature.getReturnType();
                const params = signature.getParameters();
                return Declaration.Method.make({
                    ...tags,
                    type: Option.some(this.#formatType(returns)),
                    static: statics,
                    async: this.#isPromise(returns),
                    parameters: Array.isReadonlyArrayNonEmpty(params)
                        ? Array.zipWith(params, this.#checker.getTypeOfSymbol(params), (parameter, value) => {
                              const description = this.#description(parameter);
                              const node = parameter.valueDeclaration?.resolve();
                              return Declaration.Parameter.make({ name: parameter.name, description, ...readBounds(description), type: Option.some(this.#formatType(value)), optional: node !== undefined && isParameterDeclaration(node) && (node.questionToken ?? node.initializer ?? node.dotDotDotToken) !== undefined });
                          })
                        : [],
                });
            }),
        };
    }

    #findOwner(type: Type): string | undefined {
        const match = (candidate: Type) => {
            const symbol = candidate.getSymbol();
            const resolved = symbol !== undefined && hasFlag(symbol, SymbolFlags.EnumMember) ? symbol.getParent() : symbol;
            return resolved !== undefined && (Record.has(this.#classes, resolved.name) || Record.has(this.#enumerations, resolved.name)) ? resolved.name : undefined;
        };
        return match(type) ?? (type.getBaseTypes() ?? []).values().map(match).find(Predicate.isNotUndefined);
    }

    #listClasses(types: Iterable<Type>): readonly string[] {
        const constituents = Iterator.from(types)
            .flatMap((type) => (type.isUnionType() ? type.getTypes() : [type]))
            .toArray();
        return constituents.some(({ flags }) => (flags & TypeFlags.StringLike) !== 0)
            ? []
            : Array.dedupe(
                  constituents
                      .values()
                      .map((type) => this.#findOwner(type))
                      .filter(Predicate.isNotUndefined),
              );
    }
}

class TypeScriptDeclarations extends Context.Service<TypeScriptDeclarations>()('@rasm/object-model/typescript-declarations.node/TypeScriptDeclarations', {
    make: Effect.fnUntraced(function* ({ modules, compiler }: { readonly modules: string; readonly compiler?: { readonly executable: string; readonly library: string } | undefined }) {
        const folder = resolve(modules);
        const mounts = { '/node_modules': { target: folder, host: true } };
        const libraries: CreateFileSystemWithLibOptions = compiler === undefined ? { symlinks: mounts } : { defaultLibraryPath: dirname(compiler.executable), symlinks: { ...mounts, [dirname(compiler.executable)]: { target: compiler.library, host: true } } };
        const api = yield* Effect.acquireDisposable(
            Effect.sync(
                () =>
                    new API({
                        cwd: '/',
                        fs: { ...(compiler === undefined ? Struct.Record(['directoryExists', 'fileExists', 'readFile'], serverFS.useOS) : mountedFiles), getAccessibleEntries: serverFS.error, realpath: serverFS.identity, stat: serverFS.fakeStat, writeFile: serverFS.error, removeFile: serverFS.error },
                        tsserverPath: compiler?.executable,
                    }),
            ),
        );
        return {
            load: ({ root, lib, types = [], preamble = '', enumeration }: { readonly root: string; readonly lib: readonly string[]; readonly types?: readonly string[] | undefined; readonly preamble?: string | undefined; readonly enumeration?: string | undefined }) =>
                Effect.sync(() => {
                    const offset = preamble.split('\n').length;
                    const packageRoot = resolve(folder, root);
                    const base = api.createSnapshot({
                        fileSystem: createFileSystemWithLib([[SCRIPT, formatScript(preamble, '')]], libraries),
                        createPrograms: [{ rootFiles: [SCRIPT], compilerOptions: { module: ModuleKind.ESNext, moduleResolution: ModuleResolutionKind.Bundler, strict: false, skipLibCheck: true, noEmit: true, lib: [...lib], types: [...types] } }],
                    });
                    const [program] = base.operation.createdPrograms;
                    const project = program.getProject();
                    const files = program.getSourceFileNames().filter((name) => name === packageRoot || name.startsWith(`${packageRoot}/`));
                    const reader = new DeclarationReader(project, files, Option.fromUndefinedOr(enumeration));
                    return Object.assign(new DeclarationCatalog(reader.declarations()), {
                        model: () => reader.model(),
                        check: (code: string) =>
                            Effect.sync(() => {
                                using next = base.update({ fileSystem: createFileSystemLayer([[SCRIPT, formatScript(preamble, code)]]), fileNotifications: { changed: [SCRIPT] }, ensurePrograms: true });
                                const checked = UndefinedOr.getOrThrow(next.getProject(project.id));
                                const file = checked.program.getSourceFile(SCRIPT);
                                return Iterator.concat(checked.program.getSyntacticDiagnostics(SCRIPT), checked.program.getSemanticDiagnostics(SCRIPT))
                                    .filter(({ category }) => Object.is(category, DiagnosticCategory.Error))
                                    .map((diagnostic) => {
                                        const access = file === undefined ? undefined : getTouchingPropertyName(file, diagnostic.pos).parent;
                                        const expression = access !== undefined && isPropertyAccessExpression(access) ? access.expression : undefined;
                                        const type = expression === undefined ? undefined : checked.checker.getTypeAtLocation(expression);
                                        const symbol = expression === undefined || type === undefined ? undefined : (type.getAliasSymbol() ?? type.getSymbol() ?? checked.checker.getSymbolAtLocation(expression));
                                        const typeLiteral = symbol !== undefined && hasFlag(symbol, SymbolFlags.TypeLiteral);
                                        const alias = typeLiteral ? symbol.declarations[0]?.resolve()?.parent : undefined;
                                        const name = typeLiteral ? undefined : symbol?.name;
                                        return {
                                            line: diagnostic.startPosition === undefined ? Option.none() : Option.some(diagnostic.startPosition.line - offset + 1),
                                            code: diagnostic.code,
                                            text: diagnostic.text,
                                            declared: Option.fromUndefinedOr(alias !== undefined && isTypeAliasDeclaration(alias) ? alias.name.text : name),
                                        };
                                    })
                                    .toArray();
                            }),
                    });
                }).pipe(Effect.withSpan('TypeScriptDeclarations.load')),
        };
    }),
}) {
    static readonly layer = (options: Parameters<typeof TypeScriptDeclarations.make>[0]) => Layer.effect(TypeScriptDeclarations, TypeScriptDeclarations.make(options));
    static readonly layerBundled = (directory: string) => TypeScriptDeclarations.layer({ modules: join(directory, 'node_modules'), compiler: isSea() ? { executable: join(dirname(process.execPath), 'tsc'), library: join(directory, 'typescript') } : undefined });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mountedFiles: Pick<FileSystemCallbacks, 'directoryExists' | 'fileExists' | 'readFile'> = {
    directoryExists: (folder) => statSync(folder, { throwIfNoEntry: false })?.isDirectory() ?? false,
    fileExists: (file) => statSync(file, { throwIfNoEntry: false })?.isFile() ?? false,
    readFile: UndefinedOr.liftThrowable((file) => readFileSync(file, 'utf-8')),
};
const formatScript = (preamble: string, program: string) => `${preamble}\n${program}\nexport {};\n`;
const hasFlag = (symbol: Symbol, flags: SymbolFlags) => (symbol.flags & flags) !== 0;
const decodeRange = Schema.decodeUnknownOption(Range);
const readBounds = (description: Option.Option<string>) => {
    const range = Option.flatMap(description, decodeRange);
    return { minimum: Option.map(range, (parsed) => parsed[2]), maximum: Option.map(range, (parsed) => parsed[4]) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypeScriptDeclarations };
