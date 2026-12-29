import { readFileSync, realpathSync, statSync } from 'node:fs';
import { delimiter, dirname, extname, isAbsolute, join, resolve } from 'node:path';
import process from 'node:process';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Option, Result, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INCLUDE = /^[\t ]*#[\t ]*(?:(?<embed>embed)|import|include)[\t ]*(?:"(?<quoted>[^\n"]+)"|<(?<angled>[^\n>]+)>)/gmv;
const SEARCH = /^-(?:-embed-dir=|F|I|idirafter|iframework|iquote|isystem)/v;
const LANGUAGES = new Map(Object.entries({ h: 'c', c: 'c', hh: 'cpp', hpp: 'cpp', hxx: 'cpp', cc: 'cpp', cpp: 'cpp', cxx: 'cpp', m: 'objective-c', mm: 'objective-cpp' } as const));
const SYSTEM = { c: ['C_INCLUDE_PATH'], cpp: ['CPLUS_INCLUDE_PATH'], 'objective-c': ['OBJC_INCLUDE_PATH'], 'objective-cpp': ['CPLUS_INCLUDE_PATH', 'OBJCPLUS_INCLUDE_PATH'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Includes extends Data.Class<{ readonly root: string }> {
    static readonly extensions = [...LANGUAGES.keys()];
    static readonly headers: ReadonlySet<string> = new Set(['.h', '.hh', '.hpp', '.hxx', '.h++', '.hp', '.H', '.def', '.inc', '.inl', '.ipp', '.tpp']);
    static readonly language = (file: string) => LANGUAGES.get(extname(file).slice(1)) ?? 'cpp';
    static readonly environment = ['CPATH', ...new Set(Object.values(SYSTEM).flat())] as const;
    static readonly Database = Schema.fromJsonString(Schema.Array(Schema.Struct({ ...Struct.Record(['directory', 'file'], Schema.String), output: Schema.optionalKey(Schema.String), arguments: Schema.optionalKey(Schema.NonEmptyArray(Schema.String)), command: Schema.optionalKey(Schema.String) })));
    static readonly options = (flags: readonly string[], locate?: (path: string) => string) =>
        Array.unfold(0, (index) =>
            Option.map(Array.get(flags, index), (word) => {
                const search = SEARCH.exec(word)?.[0];
                const prefix = search ?? /^(?:--config(?:=|$)|@)/v.exec(word)?.[0];
                const literal = /^-(?:[DUx]|X(?:assembler|clang(?:as)?|linker|preprocessor)|mllvm)$/v.test(word);
                const paired = literal || (search === word && !word.endsWith('=')) || word === '--config' || word === '-o';
                const operand = paired ? flags[index + 1] : word.slice(prefix?.length ?? 0);
                const path = !literal && operand !== undefined && operand !== '' && (prefix !== undefined || isAbsolute(operand)) ? (locate?.(operand) ?? operand) : operand;
                const args = paired ? [word, ...Array.fromNullishOr(path)] : [`${prefix ?? ''}${path ?? ''}`];
                return [{ word, search, path, args }, index + (paired ? 2 : 1)] as const;
            }),
        );
    static readonly search = (flags: readonly string[]) => Array.takeWhile(Includes.options(flags), ({ word }) => word !== '--').flatMap(({ search, path }) => (search === undefined || path === undefined || path === '' ? [] : [{ option: search, path }]));
    static readonly inputs = (flags: readonly string[]) => [
        ...flags.filter((word) => word.startsWith('@') && word.length > 1).map((word) => word.slice(1)),
        ...Array.takeWhile(Includes.options(flags), ({ word }) => word !== '--').flatMap(({ word, path }) => ((word === '--config' || word.startsWith('--config=')) && path !== undefined && path !== '' ? [path] : [])),
    ];

    readonly roots = Array.dedupe([this.root, realpathSync(this.root)]);
    readonly located = (absolute: string) => this.roots.map((folder) => NxWorkspace.relativize(folder, absolute)).find(NxWorkspace.isContained) ?? absolute;
    from(file: string, flags: readonly string[], directory = this.root): readonly string[] {
        const { root } = this;
        const paths = Map.groupBy(Includes.search(flags), Struct.get('option'));
        const folders = (kind: string) => (paths.get(kind) ?? []).map(({ path }) => resolve(directory, path));
        const environment = (name: string) => process.env[name]?.split(delimiter).map((path) => resolve(directory, path)) ?? [];
        const headers = [...folders('-I'), ...environment(Includes.environment[0]), ...folders('-isystem'), ...SYSTEM[Includes.language(file)].flatMap(environment), ...folders('-idirafter')];
        const quoted = [...folders('-iquote'), ...headers];
        const embedded = folders('--embed-dir=');
        const assets = new Set<string>();
        const files = Traversal.from([file], (at) => {
            const references = readFileSync(join(root, at), 'utf-8')
                .matchAll(INCLUDE)
                .flatMap(({ groups }) => {
                    const local = groups?.['quoted'];
                    const embed = groups?.['embed'] !== undefined;
                    const path = local ?? groups?.['angled'] ?? '';
                    const includes = local === undefined ? headers : quoted;
                    const search = embed ? embedded : includes;
                    const foldersToRead = local === undefined ? search : [dirname(at), ...search];
                    const found = foldersToRead
                        .values()
                        .map((folder) => resolve(root, folder, path))
                        .find((candidate) => statSync(candidate, { throwIfNoEntry: false })?.isFile() === true);
                    return Array.fromNullishOr(found)
                        .map(this.located)
                        .filter(NxWorkspace.isContained)
                        .map((name) => (embed ? Result.fail(name) : Result.succeed(name)));
                });
            const [nested, included] = Array.separate(references);
            included.forEach((asset) => {
                assets.add(asset);
            });
            return nested;
        });
        return Array.dedupe([...files, ...assets]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Includes };
