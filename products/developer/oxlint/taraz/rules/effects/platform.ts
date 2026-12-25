import fs from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import { Template } from '#/ast/template';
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

const text = (program: Program, node: Node): string => {
    const value = program.value(node)?.value;
    return typeof value === 'string' ? value : '';
};

// --- [FILE_CALLS]

const paths = (program: Program, input: ESTree.Node): readonly ESTree.Node[] =>
    program.uses(input).flatMap((use) => {
        const { member } = Node.access(use);
        const call = Node.call(use);
        const method = call && program.builtin(use);
        const name = method?.name.replace(/Sync$/v, '') ?? '';
        const isFile = method !== undefined && name !== 'glob' && (name in fs.promises || FS_ONLY.has(method.name)) && typeof Object.getOwnPropertyDescriptor(method.source === 'fs' ? fs : fs.promises, method.name)?.value === 'function';
        return member === undefined ? (call?.arguments.slice(0, isFile ? 1 + Number(DESTINATIONS.has(name)) : 0) ?? []) : paths(program, member);
    });

// --- [FILE_URLS]

const isModuleUrl = (program: Program, node: ESTree.Node | undefined): boolean => node !== undefined && Template.of('import.meta.url').match(program, node) !== undefined;

const isConverted = (program: Program, use: ESTree.Node): boolean => {
    const converter = program.builtin(Node.argument(use, 0)?.callee);
    return converter?.source === 'url' && converter.name === fileURLToPath.name;
};

const isUnchanged = (program: Program, use: ESTree.Node): boolean => {
    const { member } = Node.access(use);
    const isWritten = Node.owner(member, 'AssignmentExpression', 'left') !== undefined;
    return Node.constant(use.parent)?.id.type === 'Identifier' || (member !== undefined && !isWritten) || Node.is('TSNonNullExpression', 'TSSatisfiesExpression', 'TSAsExpression')(use.parent) || isConverted(program, use);
};

const precedes = (step: ESTree.Node, site: ESTree.Node): boolean => {
    const { parent } = step;
    const isSkipped = parent === null || Node.isCallable(parent) || Node.is('ForInStatement', 'ForOfStatement', 'TryStatement')(parent) || ('test' in parent && parent.test !== step) || (parent.type === 'LogicalExpression' && parent.left !== step);
    return !isSkipped && (Node.contains(parent, site) || precedes(parent, site));
};

const guards = (test: ESTree.Node, site: ESTree.Node): boolean => {
    const { parent } = test;
    const choice = Node.as(parent, 'ConditionalExpression', 'IfStatement');
    const both = parent?.type === 'LogicalExpression' && parent.operator === '&&' ? parent : undefined;
    return (choice?.test === test && Node.contains(choice.consequent, site)) || (both !== undefined && ((both.left === test && Node.contains(both.right, site)) || guards(both, site)));
};

const isProved = (program: Program, address: ESTree.Node, site: ESTree.Node): boolean => {
    const [given] = program.urlInput(address) ?? [];
    const input = Node.as(program.origin(given), 'Identifier');
    const isScheme = (use: ESTree.Node): boolean => {
        const { member, name } = Node.access(use);
        const test = Node.as(member?.parent, 'BinaryExpression');
        return name === 'protocol' && (test?.operator === '===' || test?.operator === '==') && [test.left, test.right].some((side) => program.value(side)?.value === fileRoot.protocol) && guards(test, site);
    };
    const uses = program.uses(address);
    return given !== undefined && (uses.some(isScheme) || [...uses, ...(program.isFixed(input) ? program.reads(input) : [])].some((use) => isConverted(program, use) && use.range[1] <= site.range[0] && precedes(use, site)));
};

const fileUrl = (program: Program, projection: Node, { isLocal = false, key = 'pathname' } = {}): ESTree.Node | undefined => {
    const member = Node.as(program.origin(projection), 'MemberExpression');
    const address = Node.key(member) === key ? program.origin(member?.object) : undefined;
    const [input, given] = program.urlInput(address) ?? [];
    const base = program.origin(given);
    const root = isLocal && isModuleUrl(program, base) ? import.meta.url : program.value(base)?.value;
    const known = program.value(input)?.value;
    const url = typeof known === 'string' ? URL.parse(known, typeof root === 'string' ? root : undefined) : undefined;
    const converter = address?.type === 'CallExpression' ? program.builtin(address.callee) : undefined;
    const isFile = (isLocal && isModuleUrl(program, program.origin(input))) || (converter?.source === 'url' && converter.name === pathToFileURL.name) || url?.protocol === fileRoot.protocol;
    return address !== undefined && member !== undefined && (isFile || isProved(program, address, member)) && program.uses(address).every((use) => use.range[0] >= member.range[0] || isUnchanged(program, use)) ? address : undefined;
};

const isPathname = (program: Program, argument: ESTree.Node): boolean => {
    const strip = Node.as(program.origin(argument), 'CallExpression');
    const method = Node.as(strip?.callee, 'MemberExpression');
    const [from, to] = (strip?.arguments ?? []).map((held) => program.value(held)?.value);
    const source = program.origin(method?.object);
    const strips = { slice: from === filePrefix.length, substring: from === filePrefix.length, replace: from === filePrefix && to === '' }[Node.key(method) ?? ''];
    return fileUrl(program, argument, { isLocal: true }) !== undefined || (strips === true && (isModuleUrl(program, source) || fileUrl(program, source, { isLocal: true, key: 'href' }) !== undefined));
};

const losesScheme = (program: Program, left: Node, right: Node): boolean => {
    const member = Node.as(left, 'MemberExpression');
    const origin = Node.key(member) === 'origin' ? program.origin(member?.object) : undefined;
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
            const single = Node.owner(service, 'YieldExpression', 'argument');
            const list = Node.owner(service, 'ArrayExpression', 'elements');
            const declarator = Node.closest(service, Node.is('VariableDeclarator'));
            const { name: method, call } = Node.access(service);
            const callback = method === 'use' ? call?.arguments[0] : undefined;
            const patterns: readonly Node[] = [
                single !== undefined && declarator?.init === single ? declarator.id : undefined,
                declarator?.init?.type === 'YieldExpression' ? Node.as(declarator.id, 'ArrayPattern')?.elements.find((_, position) => list?.elements[position] === service) : undefined,
                Node.isCallable(callback) ? callback.params[0] : undefined,
            ];
            return patterns
                .flatMap<Node>((pattern) => (pattern?.type === 'ObjectPattern' ? pattern.properties : program.reads(pattern).map((read) => read.parent)))
                .map((node) => {
                    const name = Node.key(node) ?? '';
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
                    .map((node) => ({ node, messageId: 'pathname', to: node.type === 'MemberExpression' && Node.key(node) === 'pathname' ? [{ range: node.range, text: program.text(node.object) }] : undefined })),
            MetaProperty: ({ meta, parent }, program) =>
                meta.name === 'import' &&
                LOCATIONS.has(Node.key(parent) ?? '') &&
                program.uses(parent).map((use) => {
                    const template = Node.owner(use, 'TemplateLiteral', 'expressions');
                    const sum = Node.owner(use, 'BinaryExpression', 'left');
                    const joined = Node.access(Node.owner(use, 'ArrayExpression', 'elements'));
                    const call = joined.name === 'join' ? joined.call : undefined;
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
