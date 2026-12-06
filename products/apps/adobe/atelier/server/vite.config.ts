import { copyFile, glob, readFile } from 'node:fs/promises';
import { findPackageJSON } from 'node:module';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import { checks } from '@rasm/vite/checks';
import { singleExecutable } from '@rasm/vite/single-executable';
import Macros from 'unplugin-macros/vite';
import { defineConfig, normalizePath, type Plugin, type Rolldown, withFilter } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MACRO_IMPORT = /(?:^|[^\w$])['"]?type['"]?\s*:\s*['"]macro['"]/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const requirePackageDir = (manifest: string | undefined, specifier: string): string => {
    if (manifest === undefined) {
        throw new Error(`${specifier} resolves to no package.json`);
    }
    return dirname(manifest);
};
const compilerLibDir = (): string => {
    const specifier = `@typescript/typescript-${process.platform}-${process.arch}`;
    return join(requirePackageDir(findPackageJSON(specifier, import.meta.resolve('@typescript/native/package.json')), specifier), 'lib');
};
const listFiles = (cwd: string, pattern: string): Promise<string[]> => Array.fromAsync(glob(pattern, { cwd }), (file) => join(cwd, file)).then((files) => files.toSorted());
const readAsset = ([fileName, originalFileName]: readonly [string, string]) => readFile(originalFileName).then((source) => ({ type: 'asset' as const, fileName, originalFileName, source }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const directory = import.meta.dirname;

const declarations: Plugin = {
    name: 'declarations',
    apply: 'build',
    sharedDuringBuild: true,
    buildStart(this: Rolldown.PluginContext): Promise<void> {
        const root = compilerLibDir();
        const vendorDirs = [
            requirePackageDir(findPackageJSON('@types/photoshop', import.meta.url), '@types/photoshop'),
            requirePackageDir(findPackageJSON('@adobe/premierepro', import.meta.url), '@adobe/premierepro'),
            requirePackageDir(findPackageJSON('@adobe/cc-ext-uxp-types', import.meta.url), '@adobe/cc-ext-uxp-types'),
            requirePackageDir(findPackageJSON('indesign-uxp-types', import.meta.url), 'indesign-uxp-types'),
        ];
        return Promise.all([Promise.all(vendorDirs.map((dir) => listFiles(dir, '**/{*.d.ts,package.json}'))), listFiles(root, '**/*.d.ts')])
            .then(([declared, libraries]) => Promise.all([...declared.flat().map((file) => [normalizePath(relative(directory, file)), file] as const), ...libraries.map((file) => [normalizePath(join('typescript', relative(root, file))), file] as const)].map(readAsset)))
            .then((assets) =>
                assets.forEach((asset) => {
                    this.emitFile(asset);
                }),
            );
    },
    writeBundle: ({ dir = directory }) => copyFile(join(compilerLibDir(), 'tsc.original'), join(dir, 'tsc')),
};

export default defineConfig({
    plugins: [checks(), withFilter(Macros(), { transform: { id: { include: [/\.[cm]?[jt]sx?$/u], exclude: [/node_modules/u, /\.d\.[cm]?ts$/u] }, code: MACRO_IMPORT } }), declarations, singleExecutable(join(directory, 'main.ts'), 'server')],
});
