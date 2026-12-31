import { readdirSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { delimiter, extname, isAbsolute, posix } from 'node:path';
import process from 'node:process';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Function, Option, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INCLUDE = /\/\/[^\n\r]*|\/\*[\s\S]*?\*\/|^[\t ]*#[\t ]*(?:(?<embed>embed)|import|include)[\t ]*(?:"(?<quoted>[^\n"]+)"|<(?<angled>[^\n>]+)>)/gmv;
const MAP_TOKEN = /\/\/[^\n\r]*|\/\*[\s\S]*?\*\/|"(?:\\[\s\S]|[^"\\])*"|\w+|\S/gv;
const INPUT = /^(?:--config(?:=|$)|@)/v;
const SEARCH = /^-(?:-embed-dir=|F|I|idirafter|iframework|iquote|isystem)/v;

const LANGUAGES = new Map(Object.entries({ h: 'c', c: 'c', hh: 'cpp', hpp: 'cpp', hxx: 'cpp', cc: 'cpp', cpp: 'cpp', cxx: 'cpp', m: 'objective-c', mm: 'objective-cpp' } as const));
const SYSTEM = { c: ['C_INCLUDE_PATH'], cpp: ['CPLUS_INCLUDE_PATH'], 'objective-c': ['OBJC_INCLUDE_PATH'], 'objective-cpp': ['CPLUS_INCLUDE_PATH', 'OBJCPLUS_INCLUDE_PATH'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Includes extends Data.Class<{ readonly root: string }> {
    static readonly byPath = <A>(read: (path: string) => A) => {
        const entries = new Map<string, A>();
        return (path: string) => entries.getOrInsertComputed(path, read);
    };
    static readonly Database = Schema.fromJsonString(Schema.Array(Schema.Struct({ ...Struct.Record(['directory', 'file'], Schema.String), output: Schema.optionalKey(Schema.String), arguments: Schema.optionalKey(Schema.NonEmptyArray(Schema.String)), command: Schema.optionalKey(Schema.String) })));

    static readonly environment = ['CPATH', ...new Set(Object.values(SYSTEM).flat())] as const;
    static readonly extensions = [...LANGUAGES.keys()];
    static readonly headers: ReadonlySet<string> = new Set(['.h', '.hh', '.hpp', '.hxx', '.h++', '.hp', '.H', '.def', '.inc', '.inl', '.ipp', '.tpp']);

    static readonly header = (file: string) => {
        const suffix = extname(file);
        return suffix === '' || Includes.headers.has(suffix);
    };
    static readonly language = (file: string) => LANGUAGES.get(extname(file).slice(1)) ?? 'cpp';

    static readonly #referencesIn = (text: string) =>
        text
            .replaceAll(/\\\r?\n/gv, '')
            .matchAll(INCLUDE)
            .flatMap(({ groups }) => Array.fromNullishOr(groups?.['quoted'] ?? groups?.['angled']).map((path) => ({ path, local: groups?.['quoted'] !== undefined, embed: groups?.['embed'] !== undefined })));
    static readonly options = (flags: readonly string[], locate?: (path: string) => string) =>
        Array.unfold(0, (index) =>
            Option.map(Array.get(flags, index), (word) => {
                const search = SEARCH.exec(word)?.[0];
                const prefix = search ?? INPUT.exec(word)?.[0];
                const literal = /^-(?:[DUx]|X(?:analyzer|assembler|clang(?:as)?|linker|preprocessor)|mllvm)$/v.test(word);
                const paired = literal || (search === word && !word.endsWith('=')) || word === '--config' || word === '-o';
                const operand = paired ? flags[index + 1] : word.slice(prefix?.length ?? 0);
                const path = !literal && operand !== undefined && operand !== '' && (prefix !== undefined || isAbsolute(operand)) ? (locate?.(operand) ?? operand) : operand;
                const args = paired ? [word, ...Array.fromNullishOr(path)] : [`${prefix ?? ''}${path ?? ''}`];
                return [{ word, search, path, args }, index + (paired ? 2 : 1)] as const;
            }),
        );

    static readonly inputs = (flags: readonly string[]) => Array.takeWhile(Includes.options(flags), ({ word }) => word !== '--').flatMap(({ word, path }) => (INPUT.test(word) && path !== undefined && path !== '' ? [path] : []));
    static readonly search = (flags: readonly string[]) => Array.takeWhile(Includes.options(flags), ({ word }) => word !== '--').flatMap(({ search, path }) => (search === undefined || path === undefined || path === '' ? [] : [{ option: search, path }]));

    // --- [PATHS]

    readonly #physical = realpathSync.native(this.root);
    readonly roots = Array.dedupe([this.root, this.#physical]);
    readonly located = (absolute: string) => this.roots.map((folder) => NxWorkspace.relativize(folder, absolute)).find(NxWorkspace.isContained) ?? absolute;
    readonly absolute = (path: string) => (isAbsolute(path) ? path : `${this.root}/${path}`);
    readonly real = Includes.byPath((path) => {
        const absolute = this.absolute(path);
        return UndefinedOr.match(canonical(absolute), { onUndefined: () => NxWorkspace.relativize(this.root, absolute), onDefined: (file) => NxWorkspace.relativize(this.#physical, file) });
    });
    readonly #location = Includes.byPath((path) => {
        const parent = `${path}/`.lastIndexOf('/../');
        const spelling = isAbsolute(path) ? this.located(path) : posix.normalize(path);
        const file = parent === -1 ? spelling : posix.join(this.real(path.slice(0, parent + 3)), path.slice(parent + 4));
        return { file, linked: parent !== -1 && file !== spelling };
    });
    readonly resolve = (folder: string, child: string) => {
        const target = child === '' ? '.' : child;
        return this.#location(isAbsolute(target) || folder === '.' || folder === '' ? target : `${folder}/${target}`).file;
    };
    readonly environmentPaths = (directory: string, name: (typeof Includes.environment)[number]) => {
        const value = process.env[name];
        return value === undefined || value === '' ? [] : value.split(delimiter).map((path) => this.resolve(directory, path));
    };
    readonly #stat = Includes.byPath((path) => statSync(this.absolute(path), { throwIfNoEntry: false }));
    readonly present = (path: string) => this.#stat(path)?.isFile() === true;
    readonly directory = (path: string) => this.#stat(path)?.isDirectory() === true;
    readonly #references = Includes.byPath((file) => Includes.#referencesIn(readFileSync(this.absolute(file), 'utf-8')).toArray());

    // --- [MODULES]

    readonly #entries = Includes.byPath((folder) => (this.directory(folder) ? readdirSync(this.absolute(folder), { withFileTypes: true }) : []));
    readonly links = (folder: string) =>
        this.#entries(this.real(folder))
            .filter((entry) => entry.isSymbolicLink())
            .map(({ name }) => posix.join(folder, name));
    readonly children = Includes.byPath((folder) =>
        this.#entries(this.real(folder)).flatMap((entry) => {
            const file = posix.join(folder, entry.name);
            return entry.isFile() || (entry.isSymbolicLink() && this.present(file)) ? [file] : [];
        }),
    );
    readonly #tree = Includes.byPath((folder) => {
        const directories = Traversal.from([folder], (path) => this.#entries(path).flatMap((entry) => (entry.isDirectory() ? [posix.join(path, entry.name)] : [])));
        return directories
            .flatMap(this.children)
            .map((file) => posix.relative(folder, file))
            .toSorted();
    });
    readonly files = Includes.byPath((folder) => this.#tree(this.real(folder)).map((file) => posix.join(folder, file)));
    readonly moduleMap = Includes.byPath((folder) => {
        const path = posix.join(folder, 'module.modulemap');
        const words = this.present(path) ? [...readFileSync(this.absolute(path), 'utf-8').matchAll(MAP_TOKEN)].map(([word]) => word).filter((word) => !word.startsWith('/')) : [];
        const name = words.indexOf('module');
        const uses = words.flatMap((word, index) => (word === 'use' ? Array.fromNullishOr(words[index + 1]) : []));
        const excluded = words.flatMap((word, index) => {
            const value = words[index + 2];
            return word === 'exclude' && words[index + 1] === 'header' && value?.startsWith('"') === true ? [this.real(this.resolve(folder, value.slice(1, -1).replaceAll(/\\(?<character>[\s\S])/gv, '$<character>')))] : [];
        });
        return { path, name: name === -1 ? undefined : words[name + 1], uses, excluded };
    });

    // --- [DISCOVERY]

    trace(sources: readonly string[], search: Readonly<ReturnType<typeof Includes.search>>, follow: (file: string) => boolean = Function.constTrue) {
        const candidates = new Set<string>();
        const assets = new Set<string>();
        const paths = new Map<string, readonly string[]>(sources.filter(this.present).map((file) => [file, []]));
        const lookup = (folder: string, path: string) => {
            const spelling = isAbsolute(path) ? path : `${folder}/${path}`;
            candidates.add(spelling);
            return this.present(spelling) ? this.#location(spelling).file : undefined;
        };
        const find = (roots: typeof search) =>
            Includes.byPath((path) =>
                roots
                    .values()
                    .map(({ option, path: folder }) => {
                        const slash = path.indexOf('/');
                        const framework = (section: string) => lookup(folder, `${path.slice(0, slash)}.framework/${section}/${path.slice(slash + 1)}`);
                        const searchFramework = () => (slash > 0 ? (framework('Headers') ?? framework('PrivateHeaders')) : undefined);
                        return option === '-F' || option === '-iframework' ? searchFramework() : lookup(folder, path);
                    })
                    .find((file) => file !== undefined),
            );
        const quoted = find(search.filter(({ option }) => option === '-iquote'));
        const embedded = find(search.filter(({ option }) => option === '--embed-dir='));
        const headers = find(search.filter(({ option }) => option !== '-iquote' && option !== '--embed-dir='));
        const localFile = Includes.byPath((folder) => Includes.byPath((path) => lookup(folder, path)));
        paths.forEach((ancestors, file) => {
            const parent = posix.dirname(file);
            const physical = this.real(file);
            const references = ancestors.includes(physical) || !follow(file) ? [] : this.#references(physical);
            const [nested, binary] = Array.separate(
                references.flatMap(({ path, local, embed }) => {
                    const adjacent = local || isAbsolute(path) ? localFile(parent)(path) : undefined;
                    const found = adjacent ?? (embed ? embedded(path) : ((local ? quoted(path) : undefined) ?? headers(path)));
                    return Array.fromNullishOr(found).map((name) => (embed ? Result.fail(name) : Result.succeed(name)));
                }),
            );
            const lineage = [...ancestors, physical];
            nested.forEach((path) => {
                paths.getOrInsert(path, lineage);
            });
            binary.forEach((asset) => {
                assets.add(asset);
            });
        });
        const traversed = candidates
            .values()
            .filter((path) => path.includes('/../'))
            .toArray();
        const parents = traversed.values().flatMap((path) => path.matchAll(/\/\.\.(?=\/|$)/gv).map(({ index }) => this.#location(path.slice(0, index)).file));
        const links = new Set(parents.filter((path) => !this.directory(path) || path !== this.real(path)));
        const spellings = traversed.filter((path) => this.#location(path).linked && this.present(path));
        const lookups = new Set(candidates.values().map((path) => this.#location(path).file));
        return { files: [...paths.keys()], assets, lookups, links, spellings };
    }
    dependencies(file: string, flags: readonly string[], directory = this.root) {
        const optionAliases = new Map([
            ['-F', '-I'],
            ['-iframework', '-isystem'],
        ]);
        const paths = Map.groupBy(Includes.search(flags), ({ option }) => optionAliases.get(option) ?? option);
        const folders = (kind: string) => (paths.get(kind) ?? []).map(({ option, path }) => ({ option, path: this.resolve(directory, path) }));
        const environment = (name: (typeof Includes.environment)[number]) => this.environmentPaths(directory, name).map((path) => ({ option: '-I', path }));
        const search = [...folders('-iquote'), ...folders('-I'), ...environment(Includes.environment[0]), ...folders('-isystem'), ...SYSTEM[Includes.language(file)].flatMap(environment), ...folders('-idirafter'), ...folders('--embed-dir=')];
        const { files, assets } = this.trace([file], search, NxWorkspace.isContained);
        const workspace = (entries: readonly string[]) => [...new Set([...entries, ...entries.map(this.real)].filter(NxWorkspace.isContained))];
        return { files: workspace(files), assets: workspace([...assets]) };
    }
    from(file: string, flags: readonly string[], directory = this.root): readonly string[] {
        const { files, assets } = this.dependencies(file, flags, directory);
        return [...new Set([...files, ...assets])];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonical = UndefinedOr.liftThrowable((path: string) => realpathSync.native(path));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Includes };
