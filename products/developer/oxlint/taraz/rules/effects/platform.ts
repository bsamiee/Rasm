import fs from 'node:fs';
import { pathToFileURL } from 'node:url';
import type { ESTree, Fixer } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { Templates } from '#/ast/templates';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const OUTPUT = new Set(['lines', 'streamLines', 'streamString', 'string']);
const LOCATIONS = new Set(['dirname', 'filename']);
const FILE_SCHEME = /^file:\/*$/iv;
const fileRoot = pathToFileURL('/', { windows: false });
const filePrefix = fileRoot.href.slice(0, -fileRoot.pathname.length);
const FS_ONLY = new Set([fs.createReadStream, fs.createWriteStream, fs.existsSync, fs.openAsBlob, fs.watchFile, fs.unwatchFile].map(({ name }) => name));
const DESTINATIONS = new Set([fs.copyFile, fs.cp, fs.link, fs.rename, fs.symlink].map(({ name }) => name));
const PATTERN = /[*\{\}]|:\/\//v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const text = (program: Program, node: Site): string => {
    const value = program.value(node)?.value;
    return typeof value === 'string' ? value : '';
};

// --- [FILE_CALLS]

const paths = (program: Program, input: ESTree.Node): readonly ESTree.Node[] =>
    program.uses(input).flatMap((use) => {
        const member = Nodes.owner(use, 'MemberExpression', 'object');
        const call = Nodes.call(use);
        const method = call === undefined ? undefined : program.builtin(use);
        const name = method?.name.replace(/Sync$/v, '') ?? '';
        const isFile = method !== undefined && name !== 'glob' && (name in fs.promises || FS_ONLY.has(method.name)) && typeof Object.getOwnPropertyDescriptor(method.source === 'fs' ? fs : fs.promises, method.name)?.value === 'function';
        return member === undefined ? (call?.arguments.slice(0, isFile ? 1 + Number(DESTINATIONS.has(name)) : 0) ?? []) : paths(program, member);
    });

// --- [FILE_URLS]

const isModuleUrl = (program: Program, node: ESTree.Node | undefined): boolean => node !== undefined && Templates.match(program, 'import.meta.url', node) !== undefined;

const isUnchanged = (use: ESTree.Node): boolean => {
    const member = Nodes.owner(use, 'MemberExpression', 'object');
    const isWritten = Nodes.owner(member, 'AssignmentExpression', 'left') !== undefined;
    return Nodes.constant(use.parent)?.id.type === 'Identifier' || (member !== undefined && !isWritten) || Nodes.is('TSNonNullExpression', 'TSSatisfiesExpression', 'TSAsExpression')(use.parent);
};

const fileUrl = (program: Program, projection: Site, { isLocal = false, key = 'pathname' } = {}): ESTree.Node | undefined => {
    const member = Nodes.as(program.origin(projection), 'MemberExpression');
    const address = Nodes.key(member) === key ? program.origin(member?.object) : undefined;
    const [input, given] = program.urlInput(address) ?? [];
    const base = program.origin(given);
    const root = isLocal && isModuleUrl(program, base) ? import.meta.url : program.value(base)?.value;
    const known = program.value(input)?.value;
    const url = typeof known === 'string' ? URL.parse(known, typeof root === 'string' ? root : undefined) : undefined;
    const converter = address?.type === 'CallExpression' ? program.builtin(address.callee) : undefined;
    const isFile = (isLocal && isModuleUrl(program, program.origin(input))) || (converter?.source === 'url' && converter.name === pathToFileURL.name) || url?.protocol === fileRoot.protocol;
    return address !== undefined && member !== undefined && isFile && program.uses(address).every((use) => use.range[0] >= member.range[0] || isUnchanged(use)) ? address : undefined;
};

const isPathname = (program: Program, argument: ESTree.Node): boolean => {
    const strip = Nodes.as(program.origin(argument), 'CallExpression');
    const method = Nodes.as(strip?.callee, 'MemberExpression');
    const [from, to] = (strip?.arguments ?? []).map((held) => program.value(held)?.value);
    const source = program.origin(method?.object);
    const strips = new Map([
        ['slice', from === filePrefix.length],
        ['substring', from === filePrefix.length],
        ['replace', from === filePrefix && to === ''],
    ]).get(Nodes.key(method) ?? '');
    return fileUrl(program, argument, { isLocal: true }) !== undefined || (strips === true && (isModuleUrl(program, source) || fileUrl(program, source, { isLocal: true, key: 'href' }) !== undefined));
};

const losesScheme = (program: Program, left: Site, right: Site): boolean => {
    const member = Nodes.as(left, 'MemberExpression');
    const origin = Nodes.key(member) === 'origin' ? program.origin(member?.object) : undefined;
    return origin !== undefined && origin === fileUrl(program, right);
};

const address = (node: ESTree.Node, prefix: string, isJoined: boolean) => (FILE_SCHEME.test(prefix) || isJoined) && { node, messageId: FILE_SCHEME.test(prefix) ? ('url' as const) : ('origin' as const) };

// --- [COMPOSITION] ---------------------------------------------------------------------

const platform = defineRules(import.meta.url, {
    'no-ignored-exit-code': {
        type: 'problem',
        description: 'Report process output read without its exit code',
        messages: { ignored: '`{{name}}` returns output of a failed process as if it succeeded, spawn the command and read `exitCode` beside its output' },
        uses: { ChildProcessSpawner: ['ChildProcessSpawner'] },
        member: (service, program) => {
            const single = Nodes.owner(service, 'YieldExpression', 'argument');
            const list = Nodes.owner(service, 'ArrayExpression', 'elements');
            const declarator = Nodes.closest(service, Nodes.is('VariableDeclarator'));
            const using = Nodes.owner(service, 'MemberExpression', 'object');
            const callback = Nodes.key(using) === 'use' ? Nodes.call(using)?.arguments[0] : undefined;
            const patterns: readonly Site[] = [
                single !== undefined && declarator?.init === single ? declarator.id : undefined,
                declarator?.init?.type === 'YieldExpression' ? Nodes.as(declarator.id, 'ArrayPattern')?.elements.find((_, position) => list?.elements[position] === service) : undefined,
                Nodes.isCallable(callback) ? callback.params[0] : undefined,
            ];
            return patterns
                .flatMap<Site>((pattern) => (pattern?.type === 'ObjectPattern' ? pattern.properties : program.reads(pattern).map((read) => read.parent)))
                .map((node) => {
                    const name = Nodes.key(node) ?? '';
                    return node !== null && node !== undefined && OUTPUT.has(name) && { node, messageId: 'ignored', data: { name } };
                });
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
            ImportDeclaration: (declaration, program) =>
                /^(?:node:)?fs(?:\/promises)?$/v.test(declaration.source.value) &&
                declaration.specifiers
                    .flatMap(({ local }) => program.reads(local))
                    .flatMap((use) => paths(program, use))
                    .filter((node) => isPathname(program, node))
                    .map((node) => ({ node, messageId: 'pathname', to: node.type === 'MemberExpression' && Nodes.key(node) === 'pathname' ? (fixer: Fixer) => fixer.replaceText(node, program.text(node.object)) : undefined })),
            MetaProperty: ({ meta, parent }, program) =>
                meta.name === 'import' &&
                LOCATIONS.has(Nodes.key(parent) ?? '') &&
                program.uses(parent).map((use) => {
                    const template = Nodes.owner(use, 'TemplateLiteral', 'expressions');
                    const sum = Nodes.owner(use, 'BinaryExpression', 'left');
                    const member = Nodes.owner(Nodes.owner(use, 'ArrayExpression', 'elements'), 'MemberExpression', 'object');
                    const call = Nodes.key(member) === 'join' ? Nodes.call(member) : undefined;
                    const isTemplate = template?.quasis.find(({ range }) => range[0] >= use.range[1])?.value.raw.startsWith('/') === true && !template.quasis.some(({ value }) => PATTERN.test(value.raw));
                    const isSum = sum?.operator === '+' && text(program, sum.right).startsWith('/');
                    const isJoin = text(program, call?.arguments[0]) === '/';
                    return [
                        [isTemplate, template],
                        [isSum, sum],
                        [isJoin, call],
                    ].map(([isPath, node]) => isPath === true && typeof node === 'object' && { node, messageId: 'path' });
                }),
            TemplateLiteral: (node, program) => {
                const { expressions, quasis } = node;
                return (
                    expressions.length > 0 &&
                    address(
                        node,
                        quasis[0]?.value.cooked ?? '',
                        expressions.some((part, position) => position > 0 && quasis[position]?.value.cooked === '' && losesScheme(program, expressions[position - 1], part)),
                    )
                );
            },
            BinaryExpression: (node, program) => node.operator === '+' && address(node, text(program, node.left), losesScheme(program, node.left, node.right)),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { platform };
