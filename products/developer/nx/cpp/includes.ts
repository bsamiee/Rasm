import { readFileSync, realpathSync, statSync } from 'node:fs';
import { delimiter, dirname, extname, join, resolve } from 'node:path';
import process from 'node:process';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Effect, Predicate, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const INCLUDE = /^[\t ]*#[\t ]*(?:(?<embed>embed)|import|include)[\t ]*(?:"(?<quoted>[^\n"]+)"|<(?<angled>[^\n>]+)>)/gmv;
const SEARCH = /^-(?:-embed-dir=|F|I|idirafter|iframework|iquote|isystem)/v;
const LANGUAGES = new Map(Object.entries({ h: 'c', c: 'c', hh: 'cpp', hpp: 'cpp', hxx: 'cpp', cc: 'cpp', cpp: 'cpp', cxx: 'cpp', m: 'objective-c', mm: 'objective-cpp' } as const));
const SYSTEM = { c: ['C_INCLUDE_PATH'], cpp: ['CPLUS_INCLUDE_PATH'], 'objective-c': ['OBJC_INCLUDE_PATH'], 'objective-cpp': ['CPLUS_INCLUDE_PATH', 'OBJCPLUS_INCLUDE_PATH'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class Includes extends Data.Class<{ readonly root: string }> {
    static readonly extensions = [...LANGUAGES.keys()];
    static readonly language = (file: string) => LANGUAGES.get(extname(file).slice(1)) ?? 'cpp';
    static readonly environment = ['CPATH', ...new Set(Object.values(SYSTEM).flat())] as const;
    static readonly parse = Effect.fnUntraced(function* (command: string) {
        const raw = command.split('&&');
        const words = yield* Effect.fromResult(CommandLine.template(Object.assign([...raw], { raw }), ...raw.slice(1).map(() => '&&')));
        return words.filter(Predicate.isString);
    });
    static readonly prefix = (word: string) => SEARCH.exec(word)?.[0];
    static readonly search = (flags: readonly string[]) => flags.flatMap((flag, index) => Array.fromNullishOr(Includes.prefix(flag)).map((option) => ({ option, path: flag.slice(option.length) || (flags[index + 1] ?? '') }))).filter(({ path }) => path !== '');

    readonly roots = Array.dedupe([this.root, realpathSync(this.root)]);
    readonly located = (absolute: string) => this.roots.map((folder) => NxWorkspace.relativize(folder, absolute)).find(NxWorkspace.isContained) ?? absolute;
    readonly #directives = new Map<string, readonly RegExpExecArray['groups'][]>();
    from(file: string, flags: readonly string[], directory = this.root): readonly string[] {
        const { root } = this;
        const paths = Map.groupBy(Includes.search(flags), Struct.get('option'));
        const folders = (kind: string) => (paths.get(kind) ?? []).map(({ path }) => resolve(directory, path));
        const environment = (name: string) => process.env[name]?.split(delimiter).map((path) => resolve(directory, path)) ?? [];
        const headers = [...folders('-I'), ...environment(Includes.environment[0]), ...folders('-isystem'), ...SYSTEM[Includes.language(file)].flatMap(environment), ...folders('-idirafter')];
        const quoted = [...folders('-iquote'), ...headers];
        const embedded = folders('--embed-dir=');
        const directives = (at: string) =>
            this.#directives.getOrInsertComputed(at, (path) =>
                readFileSync(join(root, path), 'utf-8')
                    .matchAll(INCLUDE)
                    .map(({ groups }) => groups)
                    .toArray(),
            );
        const resolveFrom = (at: string, local: readonly string[], angled: readonly string[]) => (groups: RegExpExecArray['groups']) => {
            const search = UndefinedOr.match(groups?.['quoted'], { onDefined: () => [dirname(at), ...local], onUndefined: () => angled });
            const path = groups?.['quoted'] ?? groups?.['angled'] ?? '';
            const found = search
                .values()
                .map((folder) => resolve(root, folder, path))
                .find((candidate) => statSync(candidate, { throwIfNoEntry: false })?.isFile() === true);
            return Array.fromNullishOr(found).map(this.located).filter(NxWorkspace.isContained);
        };
        const files = Traversal.from([file], (at) =>
            directives(at)
                .filter((groups) => groups?.['embed'] === undefined)
                .flatMap(resolveFrom(at, quoted, headers)),
        );
        return Array.dedupe([
            ...files,
            ...files.flatMap((at) =>
                directives(at)
                    .filter((groups) => groups?.['embed'] !== undefined)
                    .flatMap(resolveFrom(at, embedded, embedded)),
            ),
        ]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Includes };
