import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { createRequire, findPackageJSON, isBuiltin, registerHooks, type ResolveFnOutput, type ResolveHookContext } from 'node:module';
import { extname, relative } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { evaluate as workerRuntime } from '@rasm/nx/worker';
import { Array, Cause, Effect, Option, Result, Schema, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface WorkspacePackageRef {
    readonly root: string;
    readonly entry?: string | undefined;
}

interface Task {
    readonly entry: string;
    readonly workspaceRoot: string;
    readonly projectRoot: string;
    readonly sdksRoot?: string;
    readonly workspacePackages?: Readonly<Record<string, WorkspacePackageRef>>;
}

interface Token {
    readonly kind: 'word' | 'string' | 'punct';
    readonly value: string;
}

type ResolveNext = (specifier: string, context?: Partial<ResolveHookContext>) => ResolveFnOutput;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CODE_EXTENSIONS = new Set(['.ts', '.mts', '.cts', '.js', '.mjs', '.cjs']);
const REGEX_PRECEDING_WORDS = new Set(['return', 'case', 'throw', 'in', 'of', 'typeof', 'void', 'delete', 'await', 'yield', 'else', 'do', 'new']);
const PROBE_SPECIFIER = '__nx_pulumi_esm_resolve_probe__';
const WORD_START = /[A-Za-z_$]/u;
const WORD_PART = /[A-Za-z0-9_$]/u;

// --- [MODELS] --------------------------------------------------------------------------

const PackageName = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString }));

// --- [SERVICES] ------------------------------------------------------------------------

let capturedResolve: ResolveNext | null = null;

registerHooks({
    resolve: (specifier, context, nextResolve) => {
        if (specifier === PROBE_SPECIFIER) {
            capturedResolve = nextResolve;
            return { url: 'data:text/javascript,', shortCircuit: true };
        }
        return nextResolve(specifier, context);
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const safeRealpath = UndefinedOr.liftThrowable((at: string) => realpathSync(at));
const safeFindPackageJson = UndefinedOr.liftThrowable(findPackageJSON);
const safeFileUrlToPath = UndefinedOr.liftThrowable(fileURLToPath);
const isInsideFolder = (folder: string, target: string) => workerRuntime.isContained(relative(folder, target));
const isPunct = (token: Token | undefined, value: string) => token?.kind === 'punct' && token.value === value;
const isWord = (token: Token | undefined, value: string) => token?.kind === 'word' && token.value === value;
const nonEmptyString = (token: Token | undefined) => (token?.kind === 'string' && token.value.length > 0 ? token.value : undefined);

const canPrecedeRegex = (previous: Token | undefined): boolean => {
    if (previous === undefined) {
        return true;
    }
    if (previous.kind === 'punct') {
        return previous.value !== ')' && previous.value !== ']';
    }
    return previous.kind === 'word' && REGEX_PRECEDING_WORDS.has(previous.value);
};

const scanQuoted = (source: string, start: number, quote: string): readonly [string, number] => {
    let value = '';
    let index = start + 1;
    while (index < source.length) {
        const ch = source[index] ?? '';
        if (ch === '\\') {
            value += source[index + 1] ?? '';
            index += 2;
        } else if (ch === quote || ch === '\n') {
            return [value, index + 1] as const;
        } else {
            value += ch;
            index += 1;
        }
    }
    return [value, index] as const;
};

const scanRegex = (source: string, start: number): number => {
    let inClass = false;
    let index = start + 1;
    while (index < source.length) {
        const ch = source[index] ?? '';
        if (ch === '\\') {
            index += 2;
        } else if (ch === '[') {
            inClass = true;
            index += 1;
        } else if (ch === ']') {
            inClass = false;
            index += 1;
        } else if (ch === '/' && !inClass) {
            let end = index + 1;
            while (end < source.length && /[a-z]/iu.test(source[end] ?? '')) {
                end += 1;
            }
            return end;
        } else if (ch === '\n') {
            return index + 1;
        } else {
            index += 1;
        }
    }
    return index;
};

const scanTemplateChunk = (source: string, start: number): readonly [boolean, number] => {
    let index = start;
    while (index < source.length) {
        const ch = source[index] ?? '';
        if (ch === '\\') {
            index += 2;
        } else if (ch === '`') {
            return [false, index + 1] as const;
        } else if (ch === '$' && source[index + 1] === '{') {
            return [true, index + 2] as const;
        } else {
            index += 1;
        }
    }
    return [false, index] as const;
};

const tokenize = (source: string): readonly Token[] => {
    const tokens: Token[] = [];
    const templateDepths: number[] = [];
    let braceDepth = 0;
    let index = 0;
    const enterTemplate = (start: number) => {
        const [enteredExpr, end] = scanTemplateChunk(source, start);
        if (enteredExpr) {
            templateDepths.push(braceDepth);
            braceDepth += 1;
            tokens.push({ kind: 'punct', value: '{' });
        } else {
            tokens.push({ kind: 'punct', value: ')' });
        }
        return end;
    };
    while (index < source.length) {
        const ch = source[index] ?? '';
        const next = source[index + 1] ?? '';
        if (ch <= ' ') {
            index += 1;
        } else if (ch === '/' && next === '/') {
            const newline = source.indexOf('\n', index + 2);
            index = newline === -1 ? source.length : newline + 1;
        } else if (ch === '/' && next === '*') {
            const close = source.indexOf('*/', index + 2);
            index = close === -1 ? source.length : close + 2;
        } else if (ch === '/' && canPrecedeRegex(tokens.at(-1))) {
            index = scanRegex(source, index);
            tokens.push({ kind: 'punct', value: ')' });
        } else if (ch === "'" || ch === '"') {
            const [value, end] = scanQuoted(source, index, ch);
            tokens.push({ kind: 'string', value });
            index = end;
        } else if (ch === '`') {
            index = enterTemplate(index + 1);
        } else if (ch === '{') {
            braceDepth += 1;
            tokens.push({ kind: 'punct', value: ch });
            index += 1;
        } else if (ch === '}') {
            braceDepth = Math.max(0, braceDepth - 1);
            tokens.push({ kind: 'punct', value: ch });
            if (templateDepths.at(-1) === braceDepth) {
                templateDepths.pop();
                index = enterTemplate(index + 1);
            } else {
                index += 1;
            }
        } else if (WORD_START.test(ch)) {
            let end = index + 1;
            while (end < source.length && WORD_PART.test(source[end] ?? '')) {
                end += 1;
            }
            tokens.push({ kind: 'word', value: source.slice(index, end) });
            index = end;
        } else {
            tokens.push({ kind: 'punct', value: ch });
            index += 1;
        }
    }
    return tokens;
};

const isBracedTypeOnly = (clause: readonly Token[]): boolean => {
    if (clause.length < 2 || !isPunct(clause[0], '{') || !isPunct(clause.at(-1), '}')) {
        return false;
    }
    const items: Token[][] = [[]];
    for (const token of clause.slice(1, -1)) {
        if (isPunct(token, ',')) {
            items.push([]);
        } else {
            items.at(-1)?.push(token);
        }
    }
    const nonEmpty = items.filter((item) => item.length > 0);
    return nonEmpty.length > 0 && nonEmpty.every((item) => isWord(item[0], 'type') && item[1]?.kind === 'word' && item[1].value !== 'as');
};

const specifierFromClause = (tokens: readonly Token[], start: number): string | undefined => {
    let braceDepth = 0;
    for (let index = start; index < tokens.length; index += 1) {
        const token = tokens[index];
        if (isPunct(token, '{')) {
            braceDepth += 1;
        } else if (isPunct(token, '}')) {
            braceDepth = Math.max(0, braceDepth - 1);
        } else if (braceDepth === 0 && (isPunct(token, ';') || isPunct(token, '='))) {
            return undefined;
        } else if (braceDepth === 0 && isWord(token, 'from')) {
            const spec = nonEmptyString(tokens[index + 1]);
            return spec !== undefined && !isBracedTypeOnly(tokens.slice(start, index)) ? spec : undefined;
        }
    }
    return undefined;
};

const specifierAt = (tokens: readonly Token[], index: number): string | undefined => {
    const token = tokens[index];
    if (token?.kind !== 'word' || isPunct(tokens[index - 1], '.')) {
        return undefined;
    }
    if (token.value === 'import') {
        const next = tokens[index + 1];
        if (next?.kind === 'string') {
            return nonEmptyString(next);
        }
        if (isPunct(next, '(')) {
            return nonEmptyString(tokens[index + 2]);
        }
        if (isWord(next, 'type')) {
            if (isWord(tokens[index + 2], 'from')) {
                return nonEmptyString(tokens[index + 3]);
            }
            return isPunct(tokens[index + 2], ',') ? specifierFromClause(tokens, index + 3) : undefined;
        }
        return specifierFromClause(tokens, index + 1);
    }
    if (token.value === 'export') {
        const next = tokens[index + 1];
        return isPunct(next, '*') || isPunct(next, '{') ? specifierFromClause(tokens, index + 1) : undefined;
    }
    if (token.value === 'require') {
        return isPunct(tokens[index + 1], '(') && isPunct(tokens[index + 3], ')') ? nonEmptyString(tokens[index + 2]) : undefined;
    }
    return undefined;
};

const extractSpecifiers = (source: string): readonly string[] => {
    const tokens = tokenize(source);
    return Array.dedupe(tokens.flatMap((_, index) => Array.fromNullishOr(specifierAt(tokens, index))));
};

const packageNameFromSpecifier = (specifier: string): string => {
    const parts = specifier.split('/');
    return specifier.startsWith('@') ? parts.slice(0, 2).join('/') : (parts[0] ?? specifier);
};

const readPackageName = (manifestPath: string): Option.Option<string> =>
    Result.try(() => readFileSync(manifestPath, 'utf-8')).pipe(
        Result.flatMap((text) => Schema.decodeResult(PackageName)(text)),
        Option.getSuccess,
        Option.map(({ name }) => name),
    );

const ensureEsmResolve = Effect.fnUntraced(function* () {
    if (capturedResolve !== null) {
        return capturedResolve;
    }
    yield* Effect.tryPromise({
        try: () => import(PROBE_SPECIFIER),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to initialize Node ESM resolve hook'),
    });
    return capturedResolve;
});

const evaluate = Effect.fnUntraced(function* ({ entry, workspaceRoot, projectRoot, sdksRoot, workspacePackages = {} }: Task) {
    if (!existsSync(entry)) {
        return { exists: false, needsSelfBuild: true, needsDepBuild: false, packages: Array.empty<string>(), loaded: Array.empty<string>() };
    }
    const esmResolve = yield* ensureEsmResolve();
    const realWorkspaceRoot = safeRealpath(workspaceRoot) ?? workspaceRoot;
    const realProjectRoot = safeRealpath(projectRoot) ?? projectRoot;
    const realSdksRoot = sdksRoot === undefined ? undefined : (safeRealpath(sdksRoot) ?? sdksRoot);
    const entryReal = safeRealpath(entry) ?? entry;
    const seen = new Set<string>([entryReal]);
    const queue: string[] = [entryReal];
    const loaded: string[] = [entryReal];
    const packages = new Set<string>();
    let needsSelfBuild = false;
    let needsDepBuild = false;

    const markMissing = (at: string) => {
        if (realSdksRoot !== undefined && isInsideFolder(realSdksRoot, at)) {
            return;
        }
        if (isInsideFolder(realProjectRoot, at)) {
            needsSelfBuild = true;
        } else {
            needsDepBuild = true;
        }
    };

    const visitResolvedFile = (filePath: string, specifier: string, parentFile: string) => {
        const resolvedReal = safeRealpath(filePath) ?? filePath;
        if (!isInsideFolder(realWorkspaceRoot, resolvedReal) || resolvedReal.split(/[/\\]/u).includes('node_modules')) {
            const manifest = safeFindPackageJson(specifier, parentFile);
            packages.add(Option.getOrElse(manifest === undefined ? Option.none() : readPackageName(manifest), () => packageNameFromSpecifier(specifier)));
            return;
        }
        if (realSdksRoot !== undefined && isInsideFolder(realSdksRoot, resolvedReal)) {
            return;
        }
        if (!existsSync(resolvedReal)) {
            markMissing(resolvedReal);
            return;
        }
        if (!seen.has(resolvedReal)) {
            seen.add(resolvedReal);
            loaded.push(resolvedReal);
            if (CODE_EXTENSIONS.has(extname(resolvedReal))) {
                queue.push(resolvedReal);
            }
        }
    };

    const visitUnresolved = (specifier: string, parentFile: string) => {
        if (realSdksRoot !== undefined && isInsideFolder(realSdksRoot, parentFile)) {
            return;
        }
        if (specifier.startsWith('.') || specifier.startsWith('#')) {
            markMissing(parentFile);
            return;
        }
        const pkgName = packageNameFromSpecifier(specifier);
        const workspacePkg = workspacePackages[pkgName];
        if (workspacePkg !== undefined) {
            if (specifier === pkgName && workspacePkg.entry !== undefined && existsSync(workspacePkg.entry)) {
                visitResolvedFile(workspacePkg.entry, specifier, parentFile);
            } else {
                needsDepBuild = true;
            }
            return;
        }
        packages.add(pkgName);
    };

    const resolveSpecifier = (specifier: string, parentFile: string, parentURL: string): Option.Option<string> => {
        const esm = esmResolve === null ? Result.failVoid : Result.try(() => esmResolve(specifier, { parentURL, conditions: ['node', 'import'] }));
        if (Result.isSuccess(esm)) {
            return Option.fromUndefinedOr(esm.success.url.startsWith('file:') ? safeFileUrlToPath(esm.success.url) : undefined);
        }
        return Option.getSuccess(Result.try(() => createRequire(parentFile).resolve(specifier)));
    };

    for (const current of queue) {
        const source = CODE_EXTENSIONS.has(extname(current)) ? Result.try(() => readFileSync(current, 'utf-8')) : Result.failVoid;
        if (Result.isSuccess(source)) {
            const parentURL = pathToFileURL(current).href;
            for (const specifier of extractSpecifiers(source.success)) {
                if (!isBuiltin(specifier)) {
                    Option.match(resolveSpecifier(specifier, current, parentURL), {
                        onSome: (filePath) => {
                            visitResolvedFile(filePath, specifier, current);
                        },
                        onNone: () => {
                            visitUnresolved(specifier, current);
                        },
                    });
                }
            }
        }
    }

    return {
        exists: true,
        needsSelfBuild,
        needsDepBuild,
        packages: Array.fromIterable(packages).toSorted(),
        loaded: Array.dedupe(loaded),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
