import { execFileSync } from 'node:child_process';
import { accessSync, renameSync, rmSync } from 'node:fs';
import { join, relative } from 'node:path';
import { pid } from 'node:process';
import { workspaceRoot, writeJsonFile } from '@nx/devkit';
import { globWithWorkspaceContext, hashFile } from '@nx/devkit/internal';
import { Array, Record, String } from 'effect';
import { Analyzer } from '#/analyzer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const root = import.meta.dirname;
const sources = ['Package.swift', 'Package.resolved', 'Sources/**/*'].map((pattern) => join(relative(workspaceRoot, root), pattern));
const inputs = await globWithWorkspaceContext(workspaceRoot, sources);
const files = Record.fromIterableWith(Array.sort(inputs, String.Order), (file) => [file, hashFile(join(workspaceRoot, file))]);

execFileSync('swift', ['build', '--configuration', 'release', '--force-resolved-versions', '--no-color-diagnostics', '--disable-index-store'], { cwd: root, stdio: 'inherit' });

const binary = Analyzer.binary(root);
accessSync(binary);
const stamp = `${binary}.hash`;
const pending = `${stamp}.${pid}`;
try {
    writeJsonFile(pending, { sources, files }, { spaces: 0 });
    renameSync(pending, stamp);
} finally {
    rmSync(pending, { force: true });
}
