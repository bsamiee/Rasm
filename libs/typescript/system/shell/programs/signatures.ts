import type { Usage } from '#/programs/usage';

// --- [TYPES] ---------------------------------------------------------------------------

type Row = typeof Usage.Encoded;
type Slot = NonNullable<Row['input']>;
type Arity = Usage['flags'][number]['arity'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const word = {} as const;
const words = { count: 'rest' } as const;
const file = { roles: ['read'] } as const;
const files = { roles: ['read'], count: 'rest' } as const;
const trees = { roles: ['read'], count: 'rest', tree: true } as const;
const copy = { roles: ['read', 'copy'] } as const;
const edits = { roles: ['read', 'write'], count: 'rest' } as const;
const edit = { ...edits, count: 'optional' } as const;
const writes = { roles: ['write'], count: 'rest', tree: true } as const;
const deletes = { roles: ['delete'], count: 'rest' } as const;
const removals = { ...deletes, tree: true } as const;
const moves = { roles: ['read', 'delete'], count: 'rest', tree: true } as const;
const target = { roles: ['create', 'write'] } as const;
const targets = { ...target, count: 'rest' } as const;
const folder = { roles: ['create', 'write'], tree: true } as const;
const stdout = { roles: ['write'] } as const;
const directory = { roles: ['directory'] } as const;
const variable = { roles: ['variable'] } as const;
const variables = { ...variable, count: 'rest' } as const;
const user = { roles: ['user'] } as const;
const host = { roles: ['host'] } as const;
const container = { roles: ['container'] } as const;
const assignment = { roles: ['assignment'] } as const;
const unset = { roles: ['unset'] } as const;
const placeholder = { roles: ['placeholder'] } as const;
const code = { roles: ['code'] } as const;
const program = { roles: ['read', 'execute'] } as const;
const shell = { roles: ['shell'] } as const;
const script = { roles: ['script'] } as const;
const scripts = { ...script, count: 'rest' } as const;
const command = { roles: ['command'], count: 'rest' } as const;
const paths = /\{(?:\/{1,2}|\/?\.)?\}/u;
const replacements = /\{\d*(?:\/{1,2}|\/?\.)\}|\{\d+\}|\{[#%]\}|\{\d*=[\s\S]*?=\}/u;
const placeholders = {
    find: /\{\}/u,
    fd: new RegExp(String.raw`(?<literal>${paths.source}(?=\})|\{(?=\{)|\}(?=\}))[{}]|${paths.source}`, 'u'),
    parallel: new RegExp(String.raw`\{\}|${replacements.source}`, 'u'),
    plus: /\{\d*(?:\+\/|\+\.{1,3}|\.{2,3}|\/\.{2,3}|##|0[#%]|slot-1|seq-1|choose_k|uniq|slot|sshlogin|host|agrp|hgrp)\}|\{(?::-|:\d|##?|%%?|\/\/?|\^\^?|,,?)[^}]+\}/u,
} as const;
const wrapper = { operands: [command], interspersed: false } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const embed = (holes: RegExp, ...ends: readonly string[]) => ({ roles: ['command'], ends, holes }) as const;
const toggle = (otherwise: Slot, flagged: Slot, ...flags: readonly string[]) => [
    { ...otherwise, unless: flags },
    { ...flagged, when: flags },
];
const recurse = (slot: Slot) => toggle(slot, { ...slot, tree: true }, '-R');
const rewrite = (slot: Slot, ...flags: readonly string[]) => toggle(slot, { ...slot, roles: edits.roles }, ...flags);
const repair = (...flags: readonly string[]) => [
    { ...trees, unless: flags },
    { ...edits, tree: true, when: flags, unless: ['--diff'] },
    { ...trees, when: ['--diff'] },
];
const launch = (...names: readonly string[]) => names.map((name) => ({ name, ...wrapper }));
const flag = <A extends Arity>(arity: A, ...spellings: readonly string[]) => spellings.map((spelling) => [arity, spelling] as const);
const dash = <A extends Arity>(arity: A, ...names: readonly string[]) => names.map((name) => [arity, `--${name}`, `-${name}`] as const);
const interpret = (codes: readonly string[], ...rest: readonly Slot[]) => ({ operands: [{ ...program, count: 'optional', unless: codes }, ...rest], input: { ...code, unless: codes }, interspersed: false }) as const;

// --- [SIGNATURES] ----------------------------------------------------------------------

const fdExec = { ...embed(placeholders.fd, ';'), appends: true } as const;
const findExec = embed(placeholders.find, ';', '+');
const findOk = embed(placeholders.find, ';');
const cargoFmt = { flags: [...flag('none', '--check', '--all'), ['one', '-p', '--package'], ...flag('one', '--manifest-path', '--message-format')], values: { '--manifest-path': file } } as const;
const swiftLint = { flags: [['none', '--fix', '--autocorrect']], operands: rewrite(trees, '--fix') } as const;
const signatures: readonly Row[] = [
    { name: 'cat', operands: [files], input: copy, output: stdout, abbreviates: true },
    {
        name: 'cp',
        flags: [
            ['none', '-R', '-r', '--recursive'],
            ['one', '-t', '--target-directory'],
        ],
        values: { '-t': target },
        operands: [...recurse(files), { ...target, unless: ['-t'] }],
        abbreviates: true,
    },
    { name: 'mv', flags: [['one', '-t', '--target-directory']], values: { '-t': target }, operands: [moves, { ...target, unless: ['-t'] }], abbreviates: true },
    { name: 'rm', flags: [['none', '-R', '-r', '--recursive']], operands: recurse(deletes), abbreviates: true },
    { name: 'rmdir', operands: [deletes], abbreviates: true },
    { name: 'rsync', aliases: ['ditto'], operands: [trees, word] },
    { name: 'mkdir', operands: [{ roles: ['create'], count: 'rest' }], abbreviates: true },
    {
        name: 'ln',
        flags: [
            ['none', '-s', '--symbolic'],
            ['one', '-t', '--target-directory'],
        ],
        values: { '-t': target },
        operands: [file, files, { ...target, unless: ['-t'] }],
        abbreviates: true,
    },
    { name: 'touch', values: { '-r': file }, operands: [targets], abbreviates: true },
    { name: 'truncate', operands: [targets], abbreviates: true },
    { name: 'chmod', aliases: ['chown', 'chgrp'], flags: [['none', '-R', '--recursive']], operands: [word, ...recurse({ roles: ['write'], count: 'rest' })], abbreviates: true },
    { name: 'xattr', operands: [edits] },
    { name: 'ls', flags: [['none', '-R', '--recursive']], operands: recurse(files), output: stdout, abbreviates: true },
    { name: 'du', operands: [trees], output: stdout, abbreviates: true },
    { name: 'stat', aliases: ['file', 'realpath', 'readlink', 'wait4path'], operands: [files], output: stdout, abbreviates: true },
    { name: 'head', aliases: ['tail', 'wc', 'cut', 'nl', 'shasum', 'sha256sum', 'md5sum', 'md5', 'cksum', 'sum', 'strings', 'od', 'xxd', 'hexdump', 'rev', 'fold', 'paste', 'expand', 'unexpand', 'tac', 'more', 'less'], operands: [files], input: file, output: stdout, abbreviates: true },
    { name: 'sort', flags: [['one', '-o', '--output']], values: { '-o': target }, operands: [files], input: file, output: { ...stdout, unless: ['-o'] }, abbreviates: true },
    {
        name: 'uniq',
        operands: [
            { ...file, count: 'optional' },
            { ...target, count: 'optional' },
        ],
        input: file,
        output: stdout,
        abbreviates: true,
    },
    { name: 'tr', operands: [word, { ...word, count: 'optional' }], input: file, output: stdout, abbreviates: true },
    { name: 'tee', flags: [['none', '-a', '--append']], operands: [targets], input: copy, output: stdout, abbreviates: true },
    { name: 'shred', operands: [{ roles: ['write', 'delete'], count: 'rest' }], abbreviates: true },
    { name: 'trash', aliases: ['rimraf'], operands: [removals] },
    { name: 'mktemp', operands: [{ ...word, count: 'optional' }], output: stdout, abbreviates: true },
    { name: 'screencapture', operands: [targets] },
    {
        name: 'base64',
        flags: [
            ['one', '-i', '--input'],
            ['one', '-o', '--output'],
        ],
        values: { '-i': file, '-o': target },
        operands: [{ ...file, count: 'optional' }],
        input: { ...file, unless: ['-i'] },
        output: { ...stdout, unless: ['-o'] },
        abbreviates: true,
    },
    {
        name: 'shuf',
        flags: [
            ['none', '-e', '--echo'],
            ['one', '-i', '--input-range'],
            ['one', '-n', '--head-count'],
            ['one', '-o', '--output'],
        ],
        values: { '-o': target },
        operands: [
            { ...file, count: 'optional', unless: ['-e', '-i'] },
            { ...words, when: ['-e'] },
        ],
        input: { ...file, unless: ['-e', '-i'] },
        output: { ...stdout, unless: ['-o'] },
        abbreviates: true,
    },
    {
        name: 'sed',
        flags: [
            ['one', '-e', '--expression'],
            ['one', '-f', '--file'],
        ],
        values: { '-f': file },
        operands: [{ ...word, unless: ['-e', '-f'] }, ...rewrite(files, '-i', '--in-place')],
        input: file,
        output: { ...stdout, unless: ['-i', '--in-place'] },
        abbreviates: true,
    },
    { name: 'sd', operands: [word, word, ...toggle(edits, files, '-p')], input: file, output: stdout },
    { name: 'awk', values: { '-f': program }, operands: [{ ...code, unless: ['-f'] }, files], input: file, output: stdout },
    {
        name: 'grep',
        flags: [['none', '-R', '-r', '--recursive', '--dereference-recursive']],
        values: { '-f': file },
        operands: [{ ...word, unless: ['-e', '-f'] }, ...recurse(files)],
        input: file,
        output: stdout,
        abbreviates: true,
    },
    { name: 'rg', values: { '-f': file }, operands: [{ ...word, unless: ['-e', '-f', '--files'] }, trees], input: file, output: stdout },
    {
        name: 'fd',
        flags: [
            ['rest', '-x', '--exec'],
            ['rest', '-X', '--exec-batch'],
        ],
        values: { '-x': fdExec, '-X': fdExec },
        operands: [{ ...word, count: 'optional' }, trees],
        output: stdout,
    },
    {
        name: 'find',
        flags: [
            ...flag('rest', '-exec', '-execdir', '-ok', '-okdir'),
            ...flag('one', '-name', '-iname', '-path', '-ipath', '-regex', '-iregex', '-type', '-maxdepth', '-mindepth', '-newer', '-mtime', '-mmin', '-size', '-perm', '-user', '-group'),
            ...flag('none', '-delete', '-print', '-print0', '-prune', '-depth', '-not'),
            ['none', '-a', '-and'],
            ['none', '-o', '-or'],
        ],
        values: { '-exec': findExec, '-execdir': findExec, '-ok': findOk, '-okdir': findOk, '-newer': file, '-f': { ...file, tree: true } },
        operands: toggle(trees, moves, '-delete'),
        output: stdout,
    },
    {
        name: 'tar',
        flags: [
            ['none', '-c', '--create'],
            ['one', '-C', '--directory'],
        ],
        values: { '-C': directory },
        operands: [{ ...trees, when: ['-c'] }],
        abbreviates: true,
    },
    {
        name: 'patch',
        flags: [
            ['one', '-i', '--input'],
            ['one', '-d', '--directory'],
            ['one', '-o', '--output'],
        ],
        values: { '-i': file, '-d': directory, '-o': target },
        operands: [edit, { ...file, count: 'optional' }],
        input: { ...file, unless: ['-i'] },
        abbreviates: true,
    },
    { name: 'curl', values: { '-o': target, '-T': file, '-K': file }, operands: [{ ...host, count: 'rest' }], output: { ...stdout, unless: ['-o', '-O'] } },
    { name: 'ping', operands: [host], output: stdout },
    { name: 'nc', operands: [host, { ...word, count: 'optional' }], input: file, output: stdout },
    { name: 'ffmpeg', flags: flag('one', '-i', '-t'), values: { '-i': file }, operands: [targets] },
    { name: 'jq', flags: [['none', '-n', '--null-input']], values: { '-f': file }, operands: [{ ...word, unless: ['-f'] }, files], input: { ...file, unless: ['-n'] }, output: stdout },
    {
        name: 'yq',
        flags: [
            ['none', '-i', '--inplace'],
            ['none', '-n', '--null-input'],
            ['one', '--from-file'],
        ],
        values: { '--from-file': file },
        operands: [{ ...word, unless: ['--from-file'] }, ...rewrite(files, '-i')],
        input: { ...file, unless: ['-n'] },
        output: { ...stdout, unless: ['-i'] },
    },
    {
        name: 'duckdb',
        aliases: ['sqlite3'],
        flags: [...flag('one', '-c', '-s', '-f', '-cmd', '-init'), ['none', '-no-stdin']],
        values: { '-c': code, '-s': code, '-cmd': code, '-f': program, '-init': program },
        operands: [edit, { ...code, count: 'rest' }],
        input: { ...code, unless: ['-c', '-s', '-f', '-no-stdin'] },
        output: stdout,
    },
    { name: 'hyperfine', flags: [...flag('none', '-S', '-N'), ['one', '--shell']], values: { '-p': script, '-s': script, '-c': script, '-C': script, '--export-json': target }, output: stdout },
    { name: 'printf', flags: [['one', '-v']], values: { '-v': variable }, operands: [words], output: { ...stdout, unless: ['-v'] } },
    {
        name: 'print',
        flags: [...flag('none', '-a', '-b', '-c', '-D', '-e', '-i', '-l', '-m', '-n', '-N', '-o', '-O', '-p', '-P', '-r', '-R', '-s', '-S', '-z'), ...flag('one', '-C', '-f', '-u', '-v', '-x', '-X')],
        values: { '-v': variable },
        operands: [words],
        output: { ...stdout, unless: ['-v'] },
    },
    { name: 'test', aliases: ['['], flags: [['one', '-v']], values: { '-v': variable } },
    {
        name: 'declare',
        aliases: ['typeset', 'local', 'export', 'readonly'],
        flags: flag('none', '-a', '-A', '-E', '-f', '-F', '-g', '-h', '-H', '-i', '-I', '-k', '-l', '-L', '-m', '-n', '-p', '-r', '-R', '-t', '-T', '-u', '-U', '-W', '-x', '-z', '-Z'),
        operands: [
            { ...variables, when: ['-a', '-A', '-i', '-n'] },
            { ...words, unless: ['-a', '-A', '-i', '-n'] },
        ],
    },
    { name: 'integer', aliases: ['float'], operands: [variables] },
    { name: 'echo', operands: [words], output: stdout },
    { name: 'read', flags: [...flag('one', '-t', '-p', '-d', '-n', '-u', '-a'), ['none', '-r']], values: { '-a': variable }, operands: [variables], input: file },
    { name: 'sleep', operands: [words] },
    { name: 'eval', operands: [scripts] },
    { name: 'source', aliases: ['.'], operands: [program, words], interspersed: false },
    {
        name: 'sh',
        aliases: ['bash', 'zsh', 'dash', 'ksh', 'mksh'],
        flags: [...flag('none', '-c', '-s', '-i', '-e', '-u', '-x', '-n', '--version', '--help'), ['none', '-l', '--login'], ['one', '-o'], ['none', '-v', '--verbose']],
        operands: [{ ...shell, when: ['-c'] }, { ...word, count: 'optional', when: ['-c'] }, { ...program, count: 'optional', unless: ['-c', '-s', '--version', '--help'] }, words],
        input: { ...shell, unless: ['-c', '--version', '--help'] },
        interspersed: false,
    },
    { name: 'python', aliases: ['python3'], flags: flag('rest', '-c', '-m'), values: { '-c': code }, ...interpret(['-c', '-m'], words) },
    {
        name: 'node',
        aliases: ['tsx'],
        flags: [
            ['one', '-e', '--eval'],
            ['one', '-p', '--print'],
        ],
        values: { '-e': code, '-p': code },
        ...interpret(['-e', '-p'], words),
    },
    { name: 'perl', aliases: ['ruby'], flags: [...flag('one', '-e', '-E'), ['optional', '-i']], values: { '-e': code, '-E': code }, ...interpret(['-e', '-E'], ...rewrite(files, '-i')) },
    { name: 'osascript', values: { '-e': code }, ...interpret(['-e'], words) },
    {
        name: 'Blender',
        aliases: ['blender'],
        flags: [
            ['one', '-P', '--python'],
            ['one', '--python-expr'],
            ['none', '-b', '--background'],
        ],
        values: { '-P': program, '--python-expr': code },
        operands: [edit],
    },
    { name: 'ssh', values: { '-l': user, '-J': host, '-F': file, '-i': file }, operands: [host, scripts], input: { ...shell, unless: ['-n', '-f', '-N', '-O', '-G', '-V', '-Q'] }, output: stdout, interspersed: false },
    {
        name: 'docker',
        commands: [
            { name: 'exec', values: { '-w': directory, '-u': user, '-e': assignment }, operands: [container, command], interspersed: false },
            {
                name: 'run',
                flags: [
                    ['one', '-w', '--workdir'],
                    ['one', '-u', '--user'],
                    ['one', '-e', '--env'],
                    ['one', '-v', '--volume'],
                    ['none', '--rm'],
                ],
                values: { '-w': directory, '-u': user, '-e': assignment },
                operands: [container, command],
                interspersed: false,
            },
        ],
    },
    { name: 'kubectl', commands: [{ name: 'exec', values: { '-c': container }, operands: [container, command] }] },
    {
        name: 'sudo',
        values: { '-u': user, '-D': directory },
        operands: [
            { ...command, unless: ['-s', '-i', '-e', '-l'] },
            { ...scripts, when: ['-s', '-i'] },
            { ...edits, when: ['-e'] },
        ],
        interspersed: false,
    },
    { name: 'doas', values: { '-u': user, '-C': file }, operands: [{ ...command, unless: ['-s'] }], interspersed: false },
    {
        name: 'env',
        flags: [
            ['none', '-i', '--ignore-environment'],
            ['one', '-u', '--unset'],
            ['one', '-C', '--chdir'],
            ['one', '-S', '--split-string'],
        ],
        values: { '-i': unset, '-u': unset, '-C': directory },
        operands: [{ ...assignment, count: 'rest' }, command],
        interspersed: false,
    },
    { name: 'xargs', values: { '-I': placeholder, '-J': placeholder, '-a': file }, operands: toggle({ ...command, appends: true }, command, '-I'), interspersed: false, input: { roles: ['command'], unless: ['-a'] } },
    {
        name: 'parallel',
        flags: [
            ['one', '-j', '--jobs', '-P', '--max-procs'],
            ['one', '-I'],
            ['none', '--plus'],
        ],
        values: { '-I': placeholder, '--plus': { ...placeholder, holes: placeholders.plus } },
        operands: toggle({ ...command, holes: placeholders.parallel, appends: true }, { ...command, holes: replacements, appends: true }, '-I'),
        interspersed: false,
        input: { roles: ['command'] },
    },
    { name: 'watch', operands: toggle(scripts, command, '-x'), interspersed: false },
    { name: 'timeout', operands: [word, command], interspersed: false },
    { name: 'nohup', aliases: ['setsid', 'builtin', 'noglob', 'nocorrect', 'caffeinate', 'nice'], ...wrapper },
    { name: 'arch', flags: [['one', '-arch'], ...flag('none', '-i386', '-x86_64', '-x86_64h', '-arm64', '-arm64e')], ...wrapper },
    {
        name: 'stdbuf',
        flags: [
            ['one', '-i', '--input'],
            ['one', '-o', '--output'],
            ['one', '-e', '--error'],
        ],
        ...wrapper,
    },
    { name: 'time', flags: [['one', '-o', '--output'], ['none', '-a', '--append'], ...flag('none', '-p', '-l', '-h')], values: { '-o': target }, ...wrapper },
    { name: 'exec', flags: [...flag('none', '-c', '-l'), ['one', '-a']], ...wrapper },
    { name: 'command', flags: flag('none', '-p', '-v', '-V'), operands: toggle(command, words, '-v', '-V'), interspersed: false },
    { name: 'lockf', flags: [['one', '-t'], ...flag('none', '-k', '-n', '-s')], operands: [target, command], interspersed: false },
    {
        name: 'xcodebuild',
        flags: [
            ...flag(
                'none',
                '-alltargets',
                '-allowProvisioningDeviceRegistration',
                '-allowProvisioningUpdates',
                '-checkFirstLaunchStatus',
                '-checkForNewerComponents',
                '-create-xcframework',
                '-disable-concurrent-destination-testing',
                '-disableAutomaticPackageResolution',
                '-disablePackageRepositoryCache',
                '-downloadAllPlatforms',
                '-enumerate-tests',
                '-exportArchive',
                '-exportLocalizations',
                '-exportNotarizedApp',
                '-help',
                '-hideShellScriptEnvironment',
                '-importLocalizations',
                '-includeScreenshots',
                '-json',
                '-license',
                '-list',
                '-mergeImport',
                '-onlyUsePackageVersionsFromResolvedFile',
                '-parallelize-tests-among-destinations',
                '-parallelizeTargets',
                '-prepareDeviceSupport',
                '-quiet',
                '-resolvePackageDependencies',
                '-retry-tests-on-failure',
                '-run-tests-until-failure',
                '-runFirstLaunch',
                '-showBuildSettings',
                '-showBuildSettingsForIndex',
                '-showBuildTimingSummary',
                '-showTestPlans',
                '-showdestinations',
                '-showsdks',
                '-skipMacroValidation',
                '-skipPackagePluginValidation',
                '-skipPackageSignatureValidation',
                '-skipPackageUpdates',
                '-skipUnavailableActions',
                '-usage',
                '-verbose',
                '-version',
            ),
            ...flag(
                'one',
                '-arch',
                '-architecture',
                '-architectureVariant',
                '-archivePath',
                '-authenticationKeyID',
                '-authenticationKeyIssuerID',
                '-authenticationKeyPath',
                '-buildVersion',
                '-clonedSourcePackagesDirPath',
                '-codesizeProfileOutputDir',
                '-collect-test-diagnostics',
                '-configuration',
                '-convert-project',
                '-default-test-execution-time-allowance',
                '-defaultLanguage',
                '-defaultPackageRegistryURL',
                '-deleteComponent',
                '-derivedDataPath',
                '-destination',
                '-destination-timeout',
                '-downloadComponent',
                '-downloadPlatform',
                '-enableAddressSanitizer',
                '-enableCodeCoverage',
                '-enableCodesizeProfile',
                '-enablePerformanceTestsDiagnostics',
                '-enableThreadSanitizer',
                '-enableUndefinedBehaviorSanitizer',
                '-exportLanguage',
                '-exportOptionsPlist',
                '-exportPath',
                '-find-executable',
                '-find-library',
                '-framework',
                '-headers',
                '-importComponent',
                '-importPath',
                '-importPlatform',
                '-jobs',
                '-library',
                '-localizationPath',
                '-maximum-concurrent-test-device-destinations',
                '-maximum-concurrent-test-simulator-destinations',
                '-maximum-parallel-testing-workers',
                '-maximum-test-execution-time-allowance',
                '-modelCode',
                '-only-test-configuration',
                '-only-testing',
                '-osVersion',
                '-output',
                '-packageAuthorizationProvider',
                '-packageCachePath',
                '-packageDependencySCMToRegistryTransformation',
                '-packageFingerprintPolicy',
                '-packageSigningEntityPolicy',
                '-parallel-testing-enabled',
                '-parallel-testing-worker-count',
                '-platform',
                '-project',
                '-resultBundlePath',
                '-resultBundleVersion',
                '-resultStreamPath',
                '-scheme',
                '-scmProvider',
                '-sdk',
                '-showComponent',
                '-skip-test-configuration',
                '-skip-testing',
                '-target',
                '-test-enumeration-format',
                '-test-enumeration-output-path',
                '-test-enumeration-style',
                '-test-iterations',
                '-test-repetition-relaunch-enabled',
                '-test-timeouts-enabled',
                '-testLanguage',
                '-testPlan',
                '-testProductsPath',
                '-testRegion',
                '-toolchain',
                '-workspace',
                '-xcconfig',
                '-xctestrun',
            ),
        ],
        values: { '-derivedDataPath': folder, '-project': file, '-workspace': file, '-xcconfig': file },
    },
    {
        name: 'xcrun',
        flags: [...dash('one', 'sdk', 'toolchain'), ['none', '-f', '--find', '-find'], ['none', '-r', '--run', '-run'], ['none', '-l', '--log', '-log'], ['none', '-n', '--no-cache', '-no-cache'], ['none', '-k', '--kill-cache', '-kill-cache'], ['none', '-v', '--verbose', '-verbose']],
        operands: toggle(command, words, '-f'),
        interspersed: false,
    },
    {
        name: 'npx',
        flags: [
            ['one', '-p', '--package'],
            ['none', '-y', '--yes'],
            ['one', '-c', '--call'],
        ],
        values: { '-c': script },
        operands: [{ ...command, unless: ['-c'] }],
        interspersed: false,
    },
    {
        name: 'uvx',
        flags: [
            ['one', '--from'],
            ['one', '-w', '--with'],
            ['one', '-p', '--python'],
        ],
        ...wrapper,
    },
    { name: 'uv', commands: [...launch('run'), { name: 'tool', commands: launch('run') }] },
    { name: 'pnpm', commands: launch('exec', 'dlx') },
    { name: 'npm', aliases: ['mise'], commands: [{ name: 'exec', aliases: ['x'], ...wrapper }] },
    { name: 'poetry', aliases: ['hatch', 'doppler', 'op'], commands: launch('run') },
    { name: 'pixi', commands: launch('run', 'exec') },
    { name: 'brew', commands: [{ name: 'exec', aliases: ['x'], flags: [...flag('one', '--formulae', '--sandbox'), ['none', '--deny-network']], ...wrapper }] },
    {
        name: 'git',
        values: { '-C': directory, '--git-dir': directory, '--work-tree': directory },
        commands: [
            { name: 'add', operands: [trees] },
            {
                name: 'rm',
                operands: [
                    { ...deletes, unless: ['-r', '--cached'] },
                    { ...removals, when: ['-r'], unless: ['--cached'] },
                    { ...files, when: ['--cached'] },
                ],
            },
            { name: 'mv', operands: [moves, target] },
            { name: 'clean', operands: [removals] },
            { name: 'restore', operands: [writes] },
            {
                name: 'checkout',
                operands: [{ ...word, count: 'optional' }, writes],
            },
            { name: 'apply', operands: [files], input: file },
            { name: 'commit', values: { '-F': file } },
            { name: 'clone', operands: [host, { roles: ['create'], count: 'optional' }] },
        ],
        abbreviates: true,
    },
    { name: 'make', flags: [['optional', '-j', '--jobs']], values: { '-C': directory, '-f': file }, operands: [words], abbreviates: true },
    { name: 'ninja', flags: flag('one', '-C', '-f', '-j'), values: { '-C': directory, '-f': file }, operands: [words] },
    { name: 'cmake', flags: flag('one', '-S', '-B', '--build', '-P', '-D'), values: { '-S': file, '-B': folder, '--build': { ...edits, count: 'one', tree: true }, '-P': program } },
    { name: 'ctest', flags: [['one', '--test-dir']], values: { '--test-dir': directory } },
    { name: 'cpack', flags: flag('one', '--config', '-B'), values: { '--config': file, '-B': folder } },
    {
        name: 'clang-format',
        flags: [...dash('none', 'i', 'Werror'), ['none', '--dry-run', '-dry-run', '--n', '-n'], ...dash('one', 'style')],
        operands: rewrite(files, '-i'),
        input: file,
        output: { ...stdout, unless: ['-i'] },
    },
    {
        name: 'clang-tidy',
        flags: [
            ...dash('none', 'allow-no-checks', 'dump-config', 'enable-check-profile', 'enable-module-headers-parsing', 'experimental-custom-checks', 'explain-config', 'fix', 'fix-errors', 'fix-notes', 'help', 'help-list', 'list-checks', 'quiet', 'system-headers', 'use-color', 'verify-config', 'version'),
            ...dash('one', 'checks', 'config', 'config-file', 'exclude-header-filter', 'export-fixes', 'extra-arg', 'extra-arg-before', 'format-style', 'header-filter', 'line-filter', 'load', 'p', 'removed-arg', 'store-check-profile', 'vfsoverlay', 'warnings-as-errors'),
        ],
        values: { '--config-file': file, '--export-fixes': target, '--load': file, '-p': file, '--store-check-profile': folder, '--vfsoverlay': file },
        operands: rewrite(files, '--fix', '--fix-errors', '--fix-notes'),
    },
    {
        name: 'gersemi',
        flags: [
            ['none', '-i', '--in-place'],
            ['none', '-c', '--check'],
            ['none', '--diff'],
        ],
        operands: rewrite(trees, '-i'),
        input: file,
    },
    { name: 'rustfmt', flags: [['none', '--check'], ...flag('one', '--edition', '--config-path')], operands: toggle(edits, files, '--check'), input: file, output: stdout },
    { name: 'cargo-fmt', ...cargoFmt },
    { name: 'cargo', commands: [{ name: 'fmt', ...cargoFmt }] },
    { name: 'swiftlint', ...swiftLint, commands: [{ name: 'lint', ...swiftLint }] },
    {
        name: 'ruff',
        inherited: flag('one', '--cache-dir', '--config'),
        commands: [
            { name: 'check', flags: [...flag('none', '--fix', '--fix-only', '--diff'), ['one', '-o', '--output-file']], values: { '-o': target }, operands: repair('--fix', '--fix-only') },
            { name: 'format', flags: flag('none', '--check', '--diff'), operands: toggle({ ...edits, tree: true }, trees, '--check', '--diff') },
        ],
    },
    { name: 'ryl', flags: [...flag('none', '--fix', '--diff'), ['one', '-o', '--output-file']], values: { '-o': target }, operands: repair('--fix') },
    {
        name: 'ast-grep',
        aliases: ['sg'],
        commands: [
            {
                name: 'run',
                flags: [
                    ['one', '-p', '--pattern'],
                    ['one', '-r', '--rewrite'],
                    ['none', '-U', '--update-all'],
                    ['none', '-i', '--interactive'],
                ],
                operands: rewrite(trees, '-U', '-i'),
            },
            {
                name: 'scan',
                flags: [
                    ['none', '-U', '--update-all'],
                    ['none', '-i', '--interactive'],
                ],
                operands: rewrite(trees, '-U', '-i'),
            },
        ],
    },
    { name: 'pytest', aliases: ['ty'], operands: [trees] },
    { name: 'mypy', aliases: ['refurb'], flags: flag('one', '--cache-dir', '--config-file', '--python-version'), operands: [trees] },
    { name: 'vitest', flags: [['one', '-c', '--config'], ['one', '-r', '--root'], ['one', '-t', '--testNamePattern'], ...flag('one', '--dir', '--exclude', '--mode', '--project', '--repeats', '--reporter', '--shard')] },
    {
        name: 'playwright',
        flags: [
            ['one', '-c', '--config'],
            ['one', '-g', '--grep'],
            ['one', '-G', '--grep-invert'],
            ['one', '-j', '--workers'],
            ...flag('one', '--add-reporter', '--browser', '--global-timeout', '--last-failed-file', '--max-failures', '--output', '--project', '--repeat-each', '--reporter', '--retries', '--shard', '--test-list', '--test-list-invert', '--timeout', '--trace', '--tsconfig'),
        ],
    },
    { name: 'analyzeHeadless', flags: flag('one', '-import', '-process', '-log', '-scriptlog', '-scriptPath', '-propertiesPath', '-preScript', '-postScript', '-processor', '-cspec', '-loader', '-analysisTimeoutPerFile', '-keystore', '-max-cpu', '-librarySearchPaths') },
    { name: 'stubgen', flags: [['one', '-o', '--output']], values: { '-o': folder }, operands: [files] },
    { name: 'tsc', values: { '-p': file, '--outDir': folder }, operands: [files] },
    { name: 'pulumi', values: { '-C': directory, '--cwd': directory } },
    {
        name: 'nx',
        flags: [
            ['one', '-c', '--configuration'],
            ['one', '-p', '--projects'],
            ['one', '-t', '--targets', '--target'],
            ['none', '--skip-sync', '--skipSync'],
            ['none', '--only-cache', '--onlyCache'],
            ['none', '--only-daemon', '--onlyDaemon'],
            ['none', '--only-workspace-data', '--onlyWorkspaceData'],
        ],
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { signatures };
