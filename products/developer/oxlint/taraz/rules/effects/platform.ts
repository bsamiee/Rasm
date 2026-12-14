import fs from 'node:fs';
import type { ESTree, Fixer, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OUTPUT = new Set(['lines', 'streamLines', 'streamString', 'string']);
const LOCATIONS = new Set(['dirname', 'filename']);
const FILE_SCHEME = /^file:\/*$/iu;
const FS_ONLY = new Set([fs.createReadStream, fs.createWriteStream, fs.existsSync, fs.openAsBlob, fs.watchFile, fs.unwatchFile].map(({ name }) => name));
const DESTINATIONS = new Set([fs.copyFile, fs.cp, fs.link, fs.rename, fs.symlink].map(({ name }) => name));
const PATTERN = /[*{}]|:\/\//u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const text = (sourceCode: SourceCode, node: ESTree.Node | undefined): string => {
    const value = Scopes.value(sourceCode, node)?.value;
    return typeof value === 'string' ? value : '';
};

const paths = (sourceCode: SourceCode, input: ESTree.Node): readonly ESTree.Node[] =>
    Scopes.uses(sourceCode, input).flatMap((use) => {
        const { parent } = use;
        const call = Nodes.call(use);
        const method = call === undefined ? undefined : Scopes.builtin(sourceCode, use);
        const host = method?.source === 'fs' ? fs : fs.promises;
        const name = method?.name.replace(/Sync$/u, '');
        const file = method !== undefined && name !== undefined && name !== 'glob' && (name in fs.promises || FS_ONLY.has(method.name)) && typeof Object.getOwnPropertyDescriptor(host, method.name)?.value === 'function';
        const args = file ? call?.arguments.slice(0, DESTINATIONS.has(name) ? 2 : 1) : undefined;
        return parent?.type === 'MemberExpression' && parent.object === use ? paths(sourceCode, parent) : (args ?? []);
    });

const converted = (sourceCode: SourceCode, option: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): ESTree.Node | undefined => {
    const source = Scopes.origin(sourceCode, option);
    const call = source?.type === 'CallExpression' && !seen.has(source) ? source : undefined;
    const [start, ...rest] = Pipes.steps(sourceCode, call);
    const filtered = start !== undefined && rest.every((step) => step.type === 'CallExpression' && Members.isCore(sourceCode, step.callee, { Option: ['filter'] }));
    const flat = call !== undefined && Members.isCore(sourceCode, call.callee, { Option: ['flatMap'] }) ? Pipes.applied(sourceCode, call.callee) : undefined;
    const lifted = Scopes.origin(sourceCode, flat?.rest[0] ?? call?.callee);
    const decoder = lifted?.type === 'CallExpression' && Members.isCore(sourceCode, lifted.callee, { Option: ['liftThrowable'] }) ? Scopes.builtin(sourceCode, lifted.arguments[0]) : undefined;
    const subject = Scopes.origin(sourceCode, flat?.subject);
    const wrapped = subject?.type === 'CallExpression' && Members.isCore(sourceCode, subject.callee, { Option: ['some', 'fromNullishOr', 'liftPredicate'] }) ? subject.arguments[0] : undefined;
    const input = flat === undefined ? call?.arguments[0] : wrapped;
    const file = decoder?.source === 'url' && decoder.name === 'fileURLToPath' ? input : undefined;
    return filtered && call !== undefined ? converted(sourceCode, start, new Set([...seen, call])) : file;
};

const unchanged = (use: ESTree.Node): boolean => {
    const { parent } = use;
    return (
        (parent?.type === 'VariableDeclarator' && parent.id.type === 'Identifier' && parent.parent.type === 'VariableDeclaration' && parent.parent.kind === 'const') ||
        (parent?.type === 'MemberExpression' && parent.object === use && (parent.parent.type !== 'AssignmentExpression' || parent.parent.left !== parent)) ||
        parent?.type === 'TSNonNullExpression' ||
        parent?.type === 'TSSatisfiesExpression' ||
        parent?.type === 'TSAsExpression'
    );
};

const sameInput = (sourceCode: SourceCode, left: ESTree.Node | undefined, right: ESTree.Node | undefined): boolean => {
    const bound = left?.type === 'Identifier' ? Scopes.resolve(sourceCode, left) : undefined;
    const key = Nodes.key(left);
    return left !== undefined && bound !== undefined && right?.type === 'Identifier' && Scopes.resolve(sourceCode, right) === bound
        ? Scopes.reads(bound)
              .flatMap((read) => Scopes.uses(sourceCode, read))
              .every((use) => use.range[0] <= left.range[0] || use.range[0] >= right.range[0] || unchanged(use))
        : key !== undefined && left?.type === 'MemberExpression' && right?.type === 'MemberExpression' && key === Nodes.key(right) && sameInput(sourceCode, left.object, right.object);
};

const moduleUrl = (node: ESTree.Node | undefined) => node?.type === 'MemberExpression' && Nodes.key(node) === 'url' && node.object.type === 'MetaProperty' && node.object.meta.name === 'import';

const fileUrl = (sourceCode: SourceCode, projection: ESTree.Node | undefined, local = false, key = 'pathname') => {
    const member = Scopes.origin(sourceCode, projection);
    const address = member?.type === 'MemberExpression' && Nodes.key(member) === key ? Scopes.origin(sourceCode, member.object) : undefined;
    const call = address?.type === 'CallExpression' ? Scopes.builtin(sourceCode, address.callee) : undefined;
    const args = Scopes.urlInput(sourceCode, address);
    const base = Scopes.origin(sourceCode, args?.[1]);
    const input = Scopes.value(sourceCode, args?.[0])?.value;
    const relative = local && moduleUrl(base);
    const root = relative ? import.meta.url : Scopes.value(sourceCode, base)?.value;
    const url = typeof input === 'string' ? URL.parse(input, typeof root === 'string' ? root : undefined) : undefined;
    const callback = args?.[0] !== undefined && input === undefined ? Nodes.closest(args[0], Nodes.isCallable) : undefined;
    const owner = callback?.parent;
    const map = owner?.type === 'CallExpression' && owner.arguments.at(-1) === callback && Members.isCore(sourceCode, owner.callee, { Option: ['map', 'flatMap', 'tap'] }) ? Pipes.applied(sourceCode, owner.callee) : undefined;
    const file = (local && moduleUrl(Scopes.origin(sourceCode, args?.[0]))) || (call?.source === 'url' && call.name === 'pathToFileURL') || url?.protocol === 'file:' || (map !== undefined && sameInput(sourceCode, converted(sourceCode, map.subject), args?.[0]));
    const stable = file && address !== undefined && member !== undefined && Scopes.uses(sourceCode, address).every((use) => use.range[0] >= member.range[0] || unchanged(use));
    return stable ? address : undefined;
};

const losesScheme = (sourceCode: SourceCode, left: ESTree.Node | undefined, right: ESTree.Node | undefined) => {
    const origin = left?.type === 'MemberExpression' && Nodes.key(left) === 'origin' ? Scopes.origin(sourceCode, left.object) : undefined;
    return origin !== undefined && origin === fileUrl(sourceCode, right);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const platform = Rule.family(import.meta.url, {
    'no-ignored-exit-code': {
        type: 'problem',
        description: 'Report process output read without its exit code',
        messages: {
            ignored: '`{{name}}` returns output of a failed process as if it succeeded, spawn the command and read `exitCode` beside its output',
        },
        check: {
            Program: (_, { sourceCode }) =>
                Members.uses(sourceCode, { ChildProcessSpawner: ['ChildProcessSpawner'] })
                    .flatMap((service) => {
                        const { parent } = service;
                        const { id, init } = Nodes.closest(service, Nodes.is('VariableDeclarator')) ?? {};
                        const callback = Nodes.key(parent) === 'use' ? Nodes.call(parent)?.arguments[0] : undefined;
                        return [
                            parent?.type === 'YieldExpression' && parent === init ? id : undefined,
                            parent?.type === 'ArrayExpression' && id?.type === 'ArrayPattern' && init?.type === 'YieldExpression' ? id.elements.find((_element, position) => parent.elements[position] === service) : undefined,
                            Nodes.isCallable(callback) ? callback.params[0] : undefined,
                        ];
                    })
                    .flatMap((pattern) => (pattern?.type === 'ObjectPattern' ? pattern.properties : Scopes.reads(Scopes.declared(sourceCode, pattern)).map(({ parent }) => parent)))
                    .flatMap((node) => {
                        const name = Nodes.key(node);
                        return node !== null && name !== undefined && OUTPUT.has(name) ? [{ node, messageId: 'ignored', data: { name } }] : [];
                    }),
        },
    },
    'no-joined-path': {
        type: 'problem',
        description: 'Report file paths and URLs built from text',
        messages: {
            url: 'A file URL built from text leaves reserved characters unescaped, call `pathToFileURL` or `fileURLToPath`, or `toFileUrl` and `fromFileUrl` of `Path.Path`',
            origin: 'A file URL has the origin "null". Read its href for a URL or call fileURLToPath for a filesystem path.',
            pathname: { suggest: 'The pathname keeps URL escapes and can lose the host. Pass the file URL directly or call fileURLToPath.' },
            path: 'A path joined with `/` text ignores the host separator, call `join` of `node:path` or `Path.Path`',
        },
        check: {
            ImportDeclaration: (node, { sourceCode }) =>
                /^(?:node:)?fs(?:\/promises)?$/u.test(node.source.value)
                    ? sourceCode
                          .getDeclaredVariables(node)
                          .flatMap(Scopes.reads)
                          .flatMap((use) => paths(sourceCode, use))
                          .filter((argument) => {
                              const path = Scopes.origin(sourceCode, argument);
                              const source = path?.type === 'CallExpression' && path.callee.type === 'MemberExpression' ? Scopes.origin(sourceCode, path.callee.object) : undefined;
                              const strip = path?.type === 'CallExpression' && (moduleUrl(source) || fileUrl(sourceCode, source, true, 'href') !== undefined) ? path : undefined;
                              const method = Nodes.key(strip?.callee);
                              const offset = Scopes.value(sourceCode, strip?.arguments[0])?.value;
                              const prefix = 'file://';
                              return fileUrl(sourceCode, argument, true) !== undefined || ((method === 'slice' || method === 'substring') && offset === prefix.length) || (method === 'replace' && offset === prefix && Scopes.value(sourceCode, strip?.arguments[1])?.value === '');
                          })
                          .map((argument) => ({ node: argument, messageId: 'pathname', to: argument.type === 'MemberExpression' && Nodes.key(argument) === 'pathname' ? (fixer: Fixer) => fixer.replaceText(argument, sourceCode.getText(argument.object)) : undefined }))
                    : [],
            MetaProperty: ({ meta, parent }, { sourceCode }) =>
                (meta.name === 'import' && LOCATIONS.has(Nodes.key(parent) ?? '') ? Scopes.uses(sourceCode, parent) : [])
                    .flatMap((use) => {
                        const { parent: holder } = use;
                        const call = holder?.parent?.parent;
                        const isTemplate = holder?.type === 'TemplateLiteral' && holder.quasis.find(({ range }) => range[0] >= use.range[1])?.value.raw.startsWith('/') === true && !holder.quasis.some(({ value }) => PATTERN.test(value.raw));
                        const isConcatenated = holder?.type === 'BinaryExpression' && holder.operator === '+' && holder.left === use && text(sourceCode, holder.right).startsWith('/');
                        const isJoined = holder?.type === 'ArrayExpression' && call?.type === 'CallExpression' && Nodes.key(holder.parent) === 'join' && text(sourceCode, call.arguments[0]) === '/';
                        return [...(holder !== null && (isTemplate || isConcatenated) ? [holder] : []), ...(isJoined ? [call] : [])];
                    })
                    .map((node) => ({ node, messageId: 'path' })),
            TemplateLiteral: (node, { sourceCode }) => {
                const joined = node.expressions.some((part, i) => i > 0 && node.quasis[i]?.value.cooked === '' && losesScheme(sourceCode, node.expressions[i - 1], part));
                const prefix = node.expressions.length > 0 && FILE_SCHEME.test(node.quasis[0]?.value.cooked ?? '');
                return prefix || joined ? [{ node, messageId: prefix ? 'url' : 'origin' }] : [];
            },
            BinaryExpression: (node, { sourceCode }) => {
                const joined = node.operator === '+' && losesScheme(sourceCode, node.left, node.right);
                const prefix = node.operator === '+' && FILE_SCHEME.test(text(sourceCode, node.left));
                return prefix || joined ? [{ node, messageId: prefix ? 'url' : 'origin' }] : [];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { platform };
