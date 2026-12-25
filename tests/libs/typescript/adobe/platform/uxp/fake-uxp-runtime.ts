import { close, open, read, write } from 'node:fs';
import files from 'node:fs/promises';
import { promisify } from 'node:util';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Predicate, Record } from 'effect';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const throwErrno = (cause: unknown): never => {
    throw Predicate.hasProperty(cause, 'errno') ? { code: cause.errno } : cause;
};

const fakeUxpRuntime = Effect.fnUntraced(function* ({ plugin = {}, modules = {}, members = {} }: { readonly plugin?: Record.ReadonlyRecord<string, string>; readonly modules?: Record.ReadonlyRecord<string, unknown>; readonly members?: Record.ReadonlyRecord<string, unknown> } = {}) {
    const folder = yield* temporaryFolder({ 'temp/.keep': '', ...Record.mapKeys(plugin, (name) => `plugin/${name}`) });
    const at = (path: string) => path.replace(/^plugin-temp:/v, `${folder}/temp`).replace(/^plugin:/v, `${folder}/plugin`);
    const secrets = new Map<string, Uint8Array>();
    const fs = {
        copyFile: (from: string, to: string, flags?: number) =>
            files
                .copyFile(at(from), at(to), flags)
                .then(() => 0)
                .catch(throwErrno),
        lstat: (path: string) => files.lstat(at(path)).catch(throwErrno),
        mkdir: (path: string, options?: { readonly recursive?: boolean }) =>
            files
                .mkdir(at(path), options)
                .then(() => 0)
                .catch(throwErrno),
        readFile: (path: string) =>
            files
                .readFile(at(path))
                .then((bytes) => new Uint8Array(bytes).buffer)
                .catch(throwErrno),
        readdir: (path: string) => files.readdir(at(path)).catch(throwErrno),
        rename: (from: string, to: string) =>
            files
                .rename(at(from), at(to))
                .then(() => 0)
                .catch(throwErrno),
        rmdir: (path: string) =>
            files
                .rmdir(at(path))
                .then(() => 0)
                .catch(throwErrno),
        unlink: (path: string) =>
            files
                .unlink(at(path))
                .then(() => 0)
                .catch(throwErrno),
        writeFile: (path: string, data: Uint8Array, options?: { readonly flag?: string }) =>
            files
                .writeFile(at(path), data, options)
                .then(() => data.length)
                .catch(throwErrno),
        open: (path: string, flag: string, mode?: number) => promisify(open)(at(path), flag, mode).catch(throwErrno),
        close: (descriptor: number) =>
            promisify(close)(descriptor)
                .then(() => 0)
                .catch(throwErrno),
        read: (descriptor: number, buffer: ArrayBuffer, offset: number, length: number, position: number) => promisify(read)(descriptor, new Uint8Array(buffer), offset, length, position).catch(throwErrno),
        write: (descriptor: number, buffer: ArrayBuffer, offset: number, length: number, position: number) => promisify(write)(descriptor, new Uint8Array(buffer), offset, length, position < 0 ? null : position).catch(throwErrno),
    };
    const setup = vi.fn<(entrypoints: unknown) => void>();
    const uxp = {
        host: { applicationPath: '/Applications/Adobe Photoshop 2026/Adobe Photoshop.app' },
        entrypoints: { setup },
        ...members,
        storage: {
            localFileSystem: { getTemporaryFolder: () => Promise.resolve({ createFile: (name: string) => files.writeFile(`${folder}/temp/${name}`, '').then(() => ({ name, nativePath: `${folder}/temp/${name}` })) }) },
            secureStorage: {
                get length() {
                    return secrets.size;
                },
                key: (index: number) => [...secrets.keys()][index],
                getItem: (key: string) => Promise.resolve(secrets.get(key) ?? null),
                setItem: (key: string, value: string | Uint8Array) => Promise.resolve(secrets.set(key, typeof value === 'string' ? new TextEncoder().encode(value) : value)).then(() => undefined),
                removeItem: (key: string) => (secrets.delete(key) ? Promise.resolve() : Promise.reject(new Error(`no value for ${key}`))),
                clear: () => (secrets.size === 0 ? Promise.reject(new Error('no item to clear')) : Promise.resolve([...secrets.keys()].map((key) => secrets.delete(key))).then(() => undefined)),
            },
        },
    };
    vi.stubGlobal('require', fakeRequire({ uxp, fs, ...modules }));
    return { folder, fs, setup, temporary: () => files.readdir(`${folder}/temp`).then((names) => names.filter((name) => name !== '.keep')) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { fakeUxpRuntime };
