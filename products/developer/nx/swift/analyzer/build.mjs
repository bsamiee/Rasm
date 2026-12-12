import { execFileSync } from 'node:child_process';
import { accessSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { join, relative } from 'node:path';
import { pid } from 'node:process';
import { workspaceRoot } from '@nx/devkit';
import { globWithWorkspaceContext, hashFile } from '@nx/devkit/internal';

// --- [COMPOSITION] ---------------------------------------------------------------------

const root = import.meta.dirname;
const sources = ['Package.swift', 'Package.resolved', 'Sources/**/*'].map((pattern) => join(relative(workspaceRoot, root), pattern));
const files = Object.fromEntries((await globWithWorkspaceContext(workspaceRoot, sources)).toSorted().map((file) => [file, hashFile(join(workspaceRoot, file))]));

execFileSync('swift', ['build', '--configuration', 'release', '--scratch-path', '.build', '--force-resolved-versions', '--disable-index-store'], { cwd: root, stdio: 'inherit' });

const binary = join(root, '.build/out/Products/Release/nx-swift-analyzer');
accessSync(binary);
const stamp = `${binary}.hash`;
const pending = `${stamp}.${pid}`;
try {
    writeFileSync(pending, JSON.stringify({ sources, files }));
    renameSync(pending, stamp);
} finally {
    rmSync(pending, { force: true });
}
