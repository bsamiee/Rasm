import { execFileSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { appendFileSync, chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

// --- [CONSTANTS] ------------------------------------------------------------------------

const MANIFEST = JSON.parse(readFileSync(join(dirname(fileURLToPath(import.meta.url)), '..', 'tools.json'), 'utf8'));

// --- [OPERATIONS] -----------------------------------------------------------------------

const requireEnv = (name) => {
    const value = process.env[name];
    if (!value) {
        throw new Error(`Missing required environment variable ${name}`);
    }
    return value;
};

const writeHeredoc = (filePath, entries) => {
    const lines = entries.map(([key, value]) => {
        const delimiter = `EOF_${randomBytes(16).toString('hex')}`;
        return `${key}<<${delimiter}\n${value}\n${delimiter}`;
    });
    appendFileSync(filePath, `${lines.join('\n')}\n`, 'utf8');
};

const verifyBuffer = (buffer, hashSpec, label) => {
    const splitAt = hashSpec.indexOf(':');
    const algorithm = hashSpec.slice(0, splitAt);
    const expected = hashSpec.slice(splitAt + 1);
    const actual = createHash(algorithm).update(buffer).digest('hex');
    if (actual !== expected) {
        throw new Error(`Checksum mismatch for ${label}: expected ${hashSpec}, got ${algorithm}:${actual}`);
    }
};

const downloadVerified = async (url, hashSpec, destPath) => {
    const response = await fetch(url, { redirect: 'follow' });
    if (!response.ok) {
        throw new Error(`Download failed (${response.status}) for ${url}`);
    }
    const buffer = Buffer.from(await response.arrayBuffer());
    verifyBuffer(buffer, hashSpec, url);
    mkdirSync(dirname(destPath), { recursive: true });
    writeFileSync(destPath, buffer);
};

const extractTar = (archive, destDir, strip, flags = []) => {
    mkdirSync(destDir, { recursive: true });
    const args = [...flags, '-xf', archive, '-C', destDir];
    if (strip) {
        args.push(`--strip-components=${strip}`);
    }
    execFileSync('tar', args, { stdio: 'inherit' });
};

const findSevenZip = () => {
    const candidate = 'C:\\Program Files\\7-Zip\\7z.exe';
    return existsSync(candidate) ? candidate : '7z';
};

const extractConda = (archive, destDir) => {
    const stage = mkdtempSync(join(dirname(destDir), '.conda-'));
    try {
        execFileSync('tar', ['-xf', archive, '-C', stage], { stdio: 'inherit' });
        const inner = readdirSync(stage).find((entry) => entry.startsWith('pkg-') && entry.endsWith('.tar.zst'));
        if (!inner) {
            throw new Error(`No pkg-*.tar.zst found inside ${archive}`);
        }
        const zstPath = join(stage, inner);
        const tarPath = join(stage, 'pkg.tar');
        execFileSync(findSevenZip(), ['x', zstPath, `-o${stage}`, '-y'], { stdio: 'inherit' });
        const extractedTar = readdirSync(stage).find((entry) => entry.endsWith('.tar'));
        const finalTar = extractedTar ? join(stage, extractedTar) : tarPath;
        extractTar(finalTar, stage, 0);
        const libraryDir = join(stage, 'Library');
        const sourceDir = existsSync(libraryDir) ? libraryDir : stage;
        mkdirSync(destDir, { recursive: true });
        cpSync(sourceDir, destDir, { recursive: true, force: true });
    } finally {
        rmSync(stage, { recursive: true, force: true });
    }
};

const extractArchive = (archive, spec, destDir) => {
    switch (spec.format) {
        case 'zip':
        case 'tar.gz':
        case 'src':
            extractTar(archive, destDir, spec.strip ?? 0, spec.format === 'tar.gz' || spec.format === 'src' ? ['-z'] : []);
            return;
        case 'tar.zst': {
            const stage = mkdtempSync(join(dirname(destDir), '.zst-'));
            try {
                execFileSync(findSevenZip(), ['x', archive, `-o${stage}`, '-y'], { stdio: 'inherit' });
                const inner = readdirSync(stage).find((entry) => entry.endsWith('.tar'));
                if (!inner) {
                    throw new Error(`Missing tar payload after decompressing ${archive}`);
                }
                extractTar(join(stage, inner), destDir, spec.strip ?? 0);
            } finally {
                rmSync(stage, { recursive: true, force: true });
            }
            return;
        }
        case '7z':
            mkdirSync(destDir, { recursive: true });
            execFileSync(findSevenZip(), ['x', archive, `-o${destDir}`, '-y'], { stdio: 'inherit' });
            return;
        case 'conda':
            extractConda(archive, destDir);
            return;
        case 'exe': {
            mkdirSync(destDir, { recursive: true });
            const target = join(destDir, spec.bin);
            copyFileSync(archive, target);
            chmodSync(target, 0o755);
            return;
        }
        default:
            throw new Error(`Unsupported archive format: ${spec.format}`);
    }
};

const stampIsFresh = (stampPath, expectedKey) => existsSync(stampPath) && readFileSync(stampPath, 'utf8').trim() === expectedKey;

const writeStamp = (stampPath, key) => {
    mkdirSync(dirname(stampPath), { recursive: true });
    writeFileSync(stampPath, `${key}\n`, 'utf8');
};

const clangsharpState = (toolsRoot, workspaceRoot) => {
    const patchPath = join(workspaceRoot, '.config', 'patches', 'ClangSharp.patch');
    const patchDigest = createHash('sha256').update(readFileSync(patchPath)).digest('hex');
    return {
        stampPath: join(toolsRoot, '.stamps', 'clangsharp.stamp'),
        key: `${MANIFEST.tools['clangsharp-src'].version}:${patchDigest}`,
        patchPath,
    };
};

const needsTool = (name, spec, toolsRoot, workspaceRoot) => {
    if (name === 'clangsharp-src') {
        const { stampPath, key } = clangsharpState(toolsRoot, workspaceRoot);
        return !stampIsFresh(stampPath, key);
    }
    return !stampIsFresh(join(toolsRoot, '.stamps', `${name}.stamp`), `${spec.version}:${spec.hash}`);
};

const downloadTool = async (name, spec, downloadDir) => {
    const archivePath = join(downloadDir, `${name}-${spec.version}`);
    await downloadVerified(spec.url, spec.hash, archivePath);
    return { name, spec, archivePath };
};

const extractTool = ({ name, spec, archivePath }, toolsRoot, downloadDir) => {
    const destDir = spec.format === 'exe' ? join(toolsRoot, 'bin') : spec.format === 'src' ? join(downloadDir, `${name}-src`) : join(toolsRoot, spec.dest);
    extractArchive(archivePath, spec, destDir);
    if (spec.format !== 'src') {
        writeStamp(join(toolsRoot, '.stamps', `${name}.stamp`), `${spec.version}:${spec.hash}`);
    }
};

const parseToolchainChannel = (workspaceRoot) => {
    const raw = readFileSync(join(workspaceRoot, 'rust-toolchain.toml'), 'utf8');
    const match = raw.match(/channel\s*=\s*"([^"]+)"/);
    if (!match) {
        throw new Error('Could not parse channel from rust-toolchain.toml');
    }
    return match[1];
};

const setupRust = (toolsRoot, workspaceRoot) => {
    const channel = parseToolchainChannel(workspaceRoot);
    const rustupHome = join(toolsRoot, 'rustup');
    const cargoHome = process.env.CARGO_HOME ?? join(toolsRoot, 'cargo');
    const stampPath = join(toolsRoot, '.stamps', 'rust-toolchain.stamp');
    const rustEnv = {
        ...process.env,
        RUSTUP_HOME: rustupHome,
        CARGO_HOME: cargoHome,
    };
    const rustupInit = join(toolsRoot, 'bin', 'rustup-init.exe');
    const rustupBin = join(cargoHome, 'bin', 'rustup.exe');
    if (!existsSync(rustupBin)) {
        execFileSync(rustupInit, ['-y', '--default-toolchain', 'none', '--no-modify-path'], { env: rustEnv, stdio: 'inherit' });
    }
    if (!stampIsFresh(stampPath, channel)) {
        execFileSync(rustupBin, ['toolchain', 'install', channel, '--profile', 'minimal', '--component', 'clippy'], { env: rustEnv, stdio: 'inherit' });
        execFileSync(rustupBin, ['default', channel], { env: rustEnv, stdio: 'inherit' });
        writeStamp(stampPath, channel);
    }
    return { channel, cargoBin: join(cargoHome, 'bin'), rustupHome };
};

const setupDotnetExtras = (toolsRoot, workspaceRoot, downloadDir) => {
    const dotnetExe = join(toolsRoot, 'dotnet', 'dotnet.exe');
    const { stampPath: clangsharpStamp, key: clangsharpKey, patchPath } = clangsharpState(toolsRoot, workspaceRoot);
    if (!stampIsFresh(clangsharpStamp, clangsharpKey)) {
        const srcDir = join(downloadDir, 'clangsharp-src-src');
        execFileSync('git', ['apply', patchPath], { cwd: srcDir, stdio: 'inherit' });
        execFileSync(dotnetExe, ['publish', join(srcDir, 'sources', 'ClangSharpPInvokeGenerator', 'ClangSharpPInvokeGenerator.csproj'), '-c', 'Release', '-p:PublishAot=false', '-o', join(toolsRoot, 'clangsharp')], {
            env: { ...process.env, DOTNET_ROOT: join(toolsRoot, 'dotnet'), DOTNET_NOLOGO: '1' },
            stdio: 'inherit',
        });
        writeStamp(clangsharpStamp, clangsharpKey);
    }
    const dumpStamp = join(toolsRoot, '.stamps', 'dotnet-dump.stamp');
    if (!stampIsFresh(dumpStamp, MANIFEST.dotnetDumpVersion)) {
        execFileSync(dotnetExe, ['tool', 'install', 'dotnet-dump', '--version', MANIFEST.dotnetDumpVersion, '--tool-path', join(toolsRoot, 'bin')], {
            env: { ...process.env, DOTNET_ROOT: join(toolsRoot, 'dotnet'), DOTNET_NOLOGO: '1' },
            stdio: 'inherit',
        });
        writeStamp(dumpStamp, MANIFEST.dotnetDumpVersion);
    }
};

// --- [COMPOSITION] ----------------------------------------------------------------------

const main = async () => {
    const targetEnv = requireEnv('INPUT_ENV');
    const toolsRoot = process.env['INPUT_TOOLS-ROOT'] || 'D:\\tools';
    const workspaceRoot = process.env.GITHUB_WORKSPACE || process.cwd();
    const downloadDir = mkdtempSync(join(process.env.RUNNER_TEMP || workspaceRoot, 'win-tools-'));
    try {
        const pending = Object.entries(MANIFEST.tools).filter(([name, spec]) => (spec.env.includes('base') || spec.env.includes(targetEnv)) && needsTool(name, spec, toolsRoot, workspaceRoot));
        const downloaded = await Promise.all(pending.map(([name, spec]) => downloadTool(name, spec, downloadDir)));
        for (const item of downloaded) {
            extractTool(item, toolsRoot, downloadDir);
        }
        const pathEntries = [join(toolsRoot, 'node'), join(toolsRoot, 'bin'), join(toolsRoot, 'sqlite', 'bin'), join(toolsRoot, 'pkgconf', 'bin'), join(toolsRoot, 'make', 'bin')];
        const envEntries = [
            ['pnpm_config_manage_package_manager_versions', 'false'],
            ['CMAKE_PREFIX_PATH', join(toolsRoot, 'sqlite')],
            ['PKG_CONFIG_PATH', join(toolsRoot, 'pkgconf', 'lib', 'pkgconfig')],
        ];
        if (targetEnv === 'ci-rust') {
            const { channel, cargoBin, rustupHome } = setupRust(toolsRoot, workspaceRoot);
            pathEntries.unshift(cargoBin);
            envEntries.push(['RUSTUP_HOME', rustupHome], ['RUSTUP_TOOLCHAIN', channel]);
        }
        if (targetEnv === 'ci-dotnet') {
            setupDotnetExtras(toolsRoot, workspaceRoot, downloadDir);
            pathEntries.unshift(join(toolsRoot, 'dotnet'), join(toolsRoot, 'clangsharp'), join(toolsRoot, 'llvm', 'bin'));
            envEntries.push(['DOTNET_ROOT', join(toolsRoot, 'dotnet')], ['DOTNET_NOLOGO', '1'], ['LIBCLANG_PATH', join(toolsRoot, 'llvm', 'bin')]);
        }
        appendFileSync(requireEnv('GITHUB_PATH'), `${pathEntries.join('\n')}\n`, 'utf8');
        writeHeredoc(requireEnv('GITHUB_ENV'), envEntries);
        writeHeredoc(requireEnv('GITHUB_OUTPUT'), [['tools-root', toolsRoot]]);
    } finally {
        rmSync(downloadDir, { recursive: true, force: true });
    }
};

main().catch((error) => {
    process.stderr.write(`${error instanceof Error ? error.stack || error.message : String(error)}\n`);
    process.exitCode = 1;
});
