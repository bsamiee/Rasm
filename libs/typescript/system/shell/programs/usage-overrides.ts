import type { Usage } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

// --- [OPERANDS]

const word = {} as const;
const words = { count: 'rest' } as const;
const file = { roles: ['read'] } as const;
const files = { ...file, count: 'rest' } as const;
const trees = { ...files, isRecursive: true } as const;
const edits = { roles: ['read', 'write'], count: 'rest' } as const;
const writes = { roles: ['write'], count: 'rest' } as const;
const deletes = { roles: ['delete'], count: 'rest' } as const;
const removals = { ...deletes, isRecursive: true } as const;
const moves = { roles: ['read', 'delete'], count: 'rest', isRecursive: true } as const;
const target = { roles: ['create', 'write'] } as const;
const targets = { ...target, count: 'rest' } as const;
const folder = { ...target, isRecursive: true } as const;
const stdout = { roles: ['write'] } as const;
const directory = { roles: ['directory'] } as const;
const variable = { roles: ['variable'] } as const;
const variables = { ...variable, count: 'rest' } as const;
const user = { roles: ['user'] } as const;
const host = { roles: ['host'] } as const;
const container = { roles: ['container'] } as const;
const assignments = { roles: ['assignment'], count: 'rest' } as const;
const unset = { roles: ['unset'] } as const;
const placeholder = { roles: ['placeholder'] } as const;
const code = { roles: ['code'] } as const;
const program = { roles: ['read', 'execute'] } as const;
const shell = { roles: ['shell'] } as const;
const script = { roles: ['script'] } as const;
const scripts = { ...script, count: 'rest' } as const;
const command = { roles: ['command'], count: 'rest' } as const;
const wrapper = { operands: [command], interspersed: 0 } as const;
const inFolder = { ...writes, isRecursive: true, count: 'optional', implicit: true } as const;

// --- [PLACEHOLDERS]

const paths = /\{(?:\/{1,2}|\/?\.)?\}/v;
const replacements = /\{\d*(?:\/{1,2}|\/?\.)\}|\{\d+\}|\{[#%]\}|\{\d*=[\s\S]*?=\}/v;
const placeholders = {
    fd: new RegExp(globalThis.String.raw`(?<literal>${paths.source}(?=\})|\{(?=\{)|\}(?=\}))[{}]|${paths.source}`, 'u'),
    parallel: new RegExp(globalThis.String.raw`\{\}|${replacements.source}`, 'u'),
    plus: /\{\d*(?:\+\/|\+\.{1,3}|\.{2,3}|\/\.{2,3}|##|0[#%]|agrp|argument|argument-1|choose_k|hgrp|host|seq-1|sshlogin|uniq)\}|\{(?::-|:\d|[#%,\/^])[^\}]+\}/v,
} as const;
const findExec = { roles: ['command'], terminators: [';', '+'], placeholders: /\{\}/v } as const;
const findOperators = ['!', '(', ')', ','] as const;
const findOk = { ...findExec, terminators: [';'] } as const;
const fdExec = { ...findOk, placeholders: placeholders.fd, isInputAppended: true } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Argument = NonNullable<(typeof Usage.Encoded)['input']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const optional = (argument: Argument) => ({ ...argument, count: 'optional' }) as const;
const when = (argument: Argument, ...flags: readonly string[]) => ({ ...argument, when: flags }) as const;
const unless = (argument: Argument, ...flags: readonly string[]) => ({ ...argument, unless: flags }) as const;
const toggle = (argument: Argument, change: Argument, ...flags: readonly string[]) => [unless(argument, ...flags), when({ ...argument, ...change }, ...flags)];
const launch = (...names: readonly string[]) => names.map((name) => ({ name, ...wrapper }));
const interpret = (codes: readonly string[], ...rest: readonly Argument[]) => ({ operands: [unless(optional(program), ...codes), ...rest], input: unless(code, ...codes), interspersed: 0 }) as const;
const eitherDash = (flags: string) => flags.replaceAll(/(?<=^| )-[^ =]+/gv, '-$&|$&');

const cargoFmt = { flags: '--check --all -p|--package= --manifest-path= --message-format=', values: { '--manifest-path': file } } as const;
const swiftLint = { flags: '--fix|--autocorrect', operands: toggle(trees, edits, '--fix') } as const;
const rsyncSource = { ...trees, remotes: true } as const;
const rsyncCopy = { ...folder, remotes: true, minimumOperands: 2 } as const;
const rsyncPreview = ['-n', '--dry-run', '--list-only'] as const;
const dockerCopy = {
    name: 'cp',
    operands: [
        { ...trees, count: 'one', remotes: true },
        { ...folder, remotes: true },
    ],
} as const;
const dockerExec = { values: { '-w': directory, '-u': user, '-e': { roles: assignments.roles } }, operands: [container, command], interspersed: 0 } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const usageOverrides: readonly (typeof Usage.Encoded)[] = [
    { name: 'cat', operands: [files], input: { roles: ['read', 'copy'] }, output: stdout, abbreviates: true },
    { name: 'cp', values: { '-t': target }, operands: [...toggle(files, trees, '-R', '-r', '-a'), unless(target, '-t')], abbreviates: true },
    { name: 'mv', values: { '-t': target }, operands: [moves, unless(target, '-t')], abbreviates: true },
    { name: 'rm', flags: '-R|-r|--recursive', operands: toggle(deletes, removals, '-R'), abbreviates: true },
    { name: 'rmdir', aliases: ['unlink'], operands: [deletes], abbreviates: true },
    {
        name: 'rsync',
        operands: [
            unless(when({ ...rsyncSource, roles: moves.roles, filesOnly: true, minimumOperands: rsyncCopy.minimumOperands }, '--remove-source-files'), ...rsyncPreview),
            rsyncSource,
            ...toggle(rsyncCopy, { roles: ['create', 'write', 'delete'], isKept: true }, '--delete', '--del', '--delete-before', '--delete-during', '--delete-delay', '--delete-after', '--delete-excluded').map((argument) => unless(argument, ...(argument.unless ?? []), ...rsyncPreview)),
            unless(when({ ...rsyncCopy, roles: file.roles }, '-n', '--dry-run'), '--list-only'),
        ],
    },
    {
        name: 'scp',
        aliases: ['ditto'],
        operands: [
            { ...trees, remotes: true },
            { ...folder, remotes: true },
        ],
    },
    { name: 'install', values: { '-t': target }, operands: [unless(files, '-d'), unless(target, '-d', '-t'), when(targets, '-d')], abbreviates: true },
    { name: 'mkdir', operands: [{ roles: ['create'], count: 'rest' }], abbreviates: true },
    { name: 'ln', values: { '-t': target }, operands: [file, files, unless(target, '-t')], abbreviates: true },
    { name: 'touch', values: { '-r': file }, operands: [targets], abbreviates: true },
    { name: 'truncate', operands: [targets], abbreviates: true },
    { name: 'chmod', aliases: ['chown', 'chgrp'], operands: [word, ...toggle(writes, { isRecursive: true }, '-R')], abbreviates: true },
    { name: 'xattr', operands: [edits] },
    { name: 'ls', operands: toggle(files, trees, '-R'), output: stdout, abbreviates: true },
    { name: 'du', aliases: ['diff'], operands: [trees], output: stdout, abbreviates: true },
    { name: 'stat', aliases: ['file', 'realpath', 'readlink', 'wait4path', 'cmp', 'comm', 'join'], operands: [files], output: stdout, abbreviates: true },
    { name: 'head', aliases: 'tail wc cut nl shasum sha256sum md5sum md5 cksum sum strings od xxd hexdump rev fold paste expand unexpand tac more less'.split(' '), operands: [files], input: file, output: stdout, abbreviates: true },
    { name: 'sort', values: { '-o': target }, operands: [files], input: file, output: unless(stdout, '-o'), abbreviates: true },
    { name: 'uniq', operands: [optional(file), optional(target)], input: file, output: stdout, abbreviates: true },
    { name: 'tr', operands: [word, optional(word)], input: file, output: stdout, abbreviates: true },
    { name: 'tee', operands: [targets], input: { roles: ['read', 'copy'] }, output: stdout, abbreviates: true },
    { name: 'shred', operands: [{ roles: ['write', 'delete'], count: 'rest' }], abbreviates: true },
    { name: 'trash', aliases: ['rimraf'], operands: [removals] },
    { name: 'mktemp', operands: [optional(word)], output: stdout, abbreviates: true },
    { name: 'date', aliases: 'basename dirname df expr free getconf groups hostname id locale logname nproc numfmt pgrep printenv ps pwd seq tty uname uptime users which who whoami'.split(' '), operands: [words], output: stdout },
    { name: 'screencapture', operands: [targets] },
    { name: 'base64', flags: '-i|--input= -o|--output=', values: { '-i': file, '-o': target }, operands: [optional(file)], input: unless(file, '-i'), output: unless(stdout, '-o'), abbreviates: true },
    { name: 'shuf', flags: '-e|--echo -i|--input-range= -n|--head-count= -o|--output=', values: { '-o': target }, operands: [unless(optional(file), '-e', '-i'), when(words, '-e')], input: unless(file, '-e', '-i'), output: unless(stdout, '-o'), abbreviates: true },
    { name: 'sed', flags: '-i|--in-place[=]', values: { '-f': file, '-i': { roles: ['suffix'] } }, operands: [unless(word, '-e', '-f'), ...toggle(files, edits, '-i')], input: unless(file, '-i'), output: unless(stdout, '-i'), abbreviates: true },
    { name: 'sd', operands: [word, word, ...toggle(edits, files, '-p')], input: file, output: stdout },
    { name: 'awk', values: { '-f': program }, operands: [unless(code, '-f'), files], input: file, output: stdout },
    { name: 'grep', values: { '-f': file }, operands: [unless(word, '-e', '-f'), ...toggle(files, trees, '-R', '-r')], input: file, output: stdout, abbreviates: true },
    { name: 'rg', values: { '-f': file }, operands: [unless(word, '-e', '-f', '--files'), trees], input: file, output: stdout },
    { name: 'fd', flags: '-x|--exec=... -X|--exec-batch=...', values: { '-x': fdExec, '-X': fdExec }, operands: [optional(word), trees], output: stdout },
    {
        name: 'find',
        flags: '-exec=... -execdir=... -ok=... -okdir=... -not -a|-and -o|-or -fprint= -fprint0= -fls=',
        values: { '-exec': findExec, '-execdir': findExec, '-ok': findOk, '-okdir': findOk, '-newer': file, '-f': { ...file, isRecursive: true }, '-fprint': target, '-fprint0': target, '-fls': target },
        operands: [{ ...moves, when: ['-delete'], only: ['-delete', '-depth'], terminators: findOperators }, ...toggle({ ...trees, implicit: true, terminators: findOperators }, { ...moves, isKept: true }, '-delete'), words],
        output: stdout,
    },
    {
        name: 'tar',
        values: { '-C': directory, '-f': [when({ ...target, initial: true, remotes: true }, '-c', '-r', '-u', '-A', '--delete'), { ...file, initial: true, remotes: true }], '-T': { ...file, initial: true }, '-X': { ...file, initial: true } },
        operands: [when(moves, '--remove-files'), when(trees, '-c', '-r', '-u', '-d'), when(words, '-x', '-t', '--delete'), { ...inFolder, when: ['-x'], unless: ['-O'] }],
        undashed: true,
        abbreviates: true,
    },
    { name: 'patch', values: { '-i': file, '-d': directory, '-o': target, '-r': target }, operands: [unless(optional(edits), '-o'), when(optional(file), '-o'), optional(file), { ...inFolder, unless: ['-o', '--dry-run'] }], input: unless(file, '-i'), abbreviates: true },
    {
        name: 'curl',
        values: { '-o': target, '--output-dir': directory, '-T': { ...file, initial: true }, '-K': { ...file, initial: true }, '-D': { ...target, initial: true }, '-c': { ...target, initial: true } },
        operands: [{ ...host, count: 'rest' }, when(inFolder, '-O', '--remote-name-all')],
        output: unless(stdout, '-o', '-O', '--remote-name-all'),
    },
    { name: 'ping', operands: [host], output: stdout },
    { name: 'nc', operands: [host, optional(word)], input: file, output: stdout },
    { name: 'ffmpeg', flags: '-i= -t=', values: { '-i': file }, operands: [targets] },
    { name: 'jq', values: { '-f': file }, operands: [unless(word, '-f'), files], input: unless(file, '-n'), output: stdout },
    { name: 'yq', flags: '-i|--inplace -n|--null-input --from-file=', values: { '--from-file': file }, operands: [unless(word, '--from-file'), ...toggle(files, edits, '-i')], input: unless(file, '-n'), output: unless(stdout, '-i') },
    { name: 'duckdb', aliases: ['sqlite3'], flags: '-c= -s= -f= -cmd= -init= -no-stdin', values: { '-c': code, '-s': code, '-cmd': code, '-f': program, '-init': program }, operands: [optional(edits), { ...code, count: 'rest' }], input: unless(code, '-c', '-s', '-f', '-no-stdin'), output: stdout },
    { name: 'hyperfine', values: { '-p': script, '-s': script, '-c': script, '-C': script, '--export-json': target }, output: stdout },
    { name: 'printf', flags: '-v=', values: { '-v': variable }, operands: [words], output: unless(stdout, '-v'), interspersed: 0 },
    { name: 'print', flags: '-a -b -c -D -e -i -l -m -n -N -o -O -p -P -r -R -s -S -z -C= -f= -u= -v= -x= -X=', values: { '-v': variable }, operands: [words], output: unless(stdout, '-v') },
    { name: 'test', aliases: ['['], flags: '-b= -c= -d= -e= -f= -g= -h= -k= -n= -p= -r= -s= -t= -u= -v= -w= -x= -z= -G= -L= -N= -O= -R= -S= -a -o -eq -ne -lt -le -gt -ge -nt -ot -ef', values: { '-v': variable }, operands: [words] },
    { name: 'declare', aliases: ['typeset', 'local', 'export', 'readonly'], flags: '-a -A -E -f -F -g -h -H -i -I -k -l -L -m -n -p -r -R -t -T -u -U -W -x -z -Z', operands: toggle(words, variables, '-a', '-A', '-i', '-n') },
    { name: 'integer', aliases: ['float'], operands: [variables] },
    { name: 'echo', operands: [words], output: stdout },
    { name: 'read', flags: '-t= -p= -d= -n= -N= -u= -a= -A -i= -r -s -e -E', values: { '-a': variable }, operands: [variables], input: file, interspersed: 0 },
    { name: 'mapfile', aliases: ['readarray'], flags: '-d= -n= -O= -s= -u= -C= -c= -t', operands: [optional(variable)], input: file },
    { name: 'getopts', operands: [word, variable, words] },
    { name: 'wait', flags: '-p= -f -n', values: { '-p': variable }, operands: [words] },
    { name: 'vared', operands: [variable] },
    { name: 'strftime', flags: '-s= -n -q -r', values: { '-s': variable }, operands: [words] },
    { name: 'zparseopts', flags: '-a= -A= -D -E -F -K -M', values: { '-a': variable, '-A': variable }, operands: [words] },
    { name: 'sleep', operands: [words] },
    { name: 'eval', operands: [scripts] },
    { name: 'trap', flags: '-l -p -P', operands: [unless(script, '-l', '-p', '-P'), words], interspersed: 0 },
    { name: 'source', aliases: ['.'], operands: [program, words], interspersed: 0 },
    {
        name: 'sh',
        aliases: ['bash', 'zsh', 'dash', 'ksh', 'mksh'],
        flags: '-c -s -i -e -u -x -n --version --help -l|--login -v|--verbose -o=',
        operands: [when(shell, '-c'), when(optional(word), '-c'), unless(optional(program), '-c', '-s', '--version', '--help'), words],
        input: unless(shell, '-c', '--version', '--help'),
        interspersed: 0,
    },
    { name: 'python', aliases: ['python3'], flags: '-c=... -m=...', values: { '-c': code }, ...interpret(['-c', '-m'], words) },
    { name: 'node', aliases: ['tsx'], flags: '-e|--eval= -p|--print=', values: { '-e': code, '-p': code }, ...interpret(['-e', '-p'], words) },
    { name: 'perl', aliases: ['ruby'], flags: '-e= -E= -i[=] -a -n -p -w', values: { '-e': code, '-E': code, '-i': { roles: ['suffix'] } }, ...interpret(['-e', '-E'], ...toggle(files, edits, '-i')) },
    { name: 'osascript', values: { '-e': code }, ...interpret(['-e'], words) },
    { name: 'Blender', aliases: ['blender'], flags: '-P|--python= --python-expr= -b|--background', values: { '-P': program, '--python-expr': code }, operands: [optional(edits)] },
    { name: 'ssh', values: { '-l': user, '-J': host, '-F': file, '-i': file }, operands: [host, scripts], input: unless(shell, '-n', '-f', '-N', '-O', '-G', '-V', '-Q'), output: stdout, interspersed: 1 },
    { name: 'docker', commands: [{ name: 'exec', ...dockerExec }, { name: 'run', flags: '-w|--workdir= -u|--user= -e|--env= -v|--volume= --rm', ...dockerExec }, dockerCopy, { name: 'container', commands: [dockerCopy] }, { name: 'compose', commands: ['exec', 'run'].map((name) => ({ name, ...dockerExec })) }] },
    { name: 'kubectl', commands: [{ name: 'exec', values: { '-c': container }, operands: [container, command] }] },
    { name: 'sudo', values: { '-u': user, '-D': directory }, clears: unless(word, '-E'), operands: [assignments, unless(command, '-s', '-i', '-e', '-l'), when(scripts, '-s', '-i'), when(edits, '-e'), when(words, '-l')], interspersed: 0 },
    { name: 'su', values: { '-c': script, '--session-command': script }, clears: unless(word, '-m', '-p'), operands: [optional(user), words], input: unless(shell, '-c', '--session-command') },
    { name: 'chroot', operands: [container, command], interspersed: 0 },
    { name: 'script', values: { '-c': script, '-O': target, '-B': target, '-I': target }, operands: [optional(target), command], interspersed: 1 },
    { name: 'doas', values: { '-u': user, '-C': file }, clears: word, operands: [unless(command, '-s')], interspersed: 0 },
    { name: 'env', values: { '-u': unset, '-C': directory, '-S': script }, clears: when(unset, '-i'), operands: [assignments, command], interspersed: 0 },
    { name: 'xargs', values: { '-I': placeholder, '-J': placeholder, '-a': file }, operands: toggle({ ...command, isInputAppended: true }, { isInputAppended: false }, '-I'), interspersed: 0, input: { roles: ['command'], unless: ['-a'] } },
    {
        name: 'parallel',
        flags: '-j|--jobs|-P|--max-procs= -I= --plus',
        values: { '-I': placeholder, '--plus': { ...placeholder, placeholders: placeholders.plus } },
        operands: [...toggle({ ...command, placeholders: placeholders.parallel, isInputAppended: true, terminators: [':::', '::::', ':::+', '::::+'] }, { placeholders: replacements }, '-I'), words],
        interspersed: 0,
        input: { roles: ['command'] },
    },
    { name: 'watch', operands: toggle(scripts, command, '-x'), interspersed: 0 },
    { name: 'timeout', operands: [word, command], interspersed: 0 },
    { name: 'nohup', aliases: ['setsid', 'builtin', 'noglob', 'nocorrect', 'caffeinate', 'nice'], ...wrapper },
    { name: 'arch', flags: '-arch= -i386 -x86_64 -x86_64h -arm64 -arm64e', ...wrapper },
    { name: 'stdbuf', flags: '-i|--input= -o|--output= -e|--error=', ...wrapper },
    { name: 'time', flags: '-o|--output= -a|--append -p -l -h', values: { '-o': target }, ...wrapper },
    { name: 'exec', flags: '-c -l -a=', ...wrapper },
    { name: 'command', flags: '-p -v -V', operands: toggle(command, { roles: [] }, '-v', '-V'), interspersed: 0 },
    { name: 'lockf', flags: '-t= -k -n -s', operands: [target, command], interspersed: 0 },
    {
        name: 'xcodebuild',
        flags: '-alltargets -allowProvisioningDeviceRegistration -allowProvisioningUpdates -checkFirstLaunchStatus -checkForNewerComponents -create-xcframework -disable-concurrent-destination-testing -disableAutomaticPackageResolution -disablePackageRepositoryCache -downloadAllPlatforms -enumerate-tests -exportArchive -exportLocalizations -exportNotarizedApp -help -hideShellScriptEnvironment -importLocalizations -includeScreenshots -json -license -list -mergeImport -onlyUsePackageVersionsFromResolvedFile -parallelize-tests-among-destinations -parallelizeTargets -prepareDeviceSupport -quiet -resolvePackageDependencies -retry-tests-on-failure -run-tests-until-failure -runFirstLaunch -showBuildSettings -showBuildSettingsForIndex -showBuildTimingSummary -showTestPlans -showdestinations -showsdks -skipMacroValidation -skipPackagePluginValidation -skipPackageSignatureValidation -skipPackageUpdates -skipUnavailableActions -usage -verbose -version -arch= -architecture= -architectureVariant= -archivePath= -authenticationKeyID= -authenticationKeyIssuerID= -authenticationKeyPath= -buildVersion= -clonedSourcePackagesDirPath= -codesizeProfileOutputDir= -collect-test-diagnostics= -configuration= -convert-project= -default-test-execution-time-allowance= -defaultLanguage= -defaultPackageRegistryURL= -deleteComponent= -derivedDataPath= -destination= -destination-timeout= -downloadComponent= -downloadPlatform= -enableAddressSanitizer= -enableCodeCoverage= -enableCodesizeProfile= -enablePerformanceTestsDiagnostics= -enableThreadSanitizer= -enableUndefinedBehaviorSanitizer= -exportLanguage= -exportOptionsPlist= -exportPath= -find-executable= -find-library= -framework= -headers= -importComponent= -importPath= -importPlatform= -jobs= -library= -localizationPath= -maximum-concurrent-test-device-destinations= -maximum-concurrent-test-simulator-destinations= -maximum-parallel-testing-workers= -maximum-test-execution-time-allowance= -modelCode= -only-test-configuration= -only-testing= -osVersion= -output= -packageAuthorizationProvider= -packageCachePath= -packageDependencySCMToRegistryTransformation= -packageFingerprintPolicy= -packageSigningEntityPolicy= -parallel-testing-enabled= -parallel-testing-worker-count= -platform= -project= -resultBundlePath= -resultBundleVersion= -resultStreamPath= -scheme= -scmProvider= -sdk= -showComponent= -skip-test-configuration= -skip-testing= -target= -test-enumeration-format= -test-enumeration-output-path= -test-enumeration-style= -test-iterations= -test-repetition-relaunch-enabled= -test-timeouts-enabled= -testLanguage= -testPlan= -testProductsPath= -testRegion= -toolchain= -workspace= -xcconfig= -xctestrun=',
        values: { '-derivedDataPath': folder, '-project': file, '-workspace': file, '-xcconfig': file },
    },
    { name: 'xcrun', flags: '-sdk|--sdk= -toolchain|--toolchain= -f|--find|-find -r|--run|-run -l|--log|-log -n|--no-cache|-no-cache -k|--kill-cache|-kill-cache -v|--verbose|-verbose', operands: toggle(command, { roles: [] }, '-f'), interspersed: 0 },
    { name: 'npx', flags: '-p|--package= -c|--call= -y|--yes', values: { '-c': script }, operands: [unless(command, '-c')], interspersed: 0 },
    { name: 'uvx', flags: '--from= -w|--with= -p|--python=', ...wrapper },
    { name: 'uv', commands: [...launch('run'), { name: 'tool', commands: launch('run') }] },
    { name: 'pnpm', commands: launch('exec', 'dlx') },
    { name: 'npm', commands: [{ name: 'exec', aliases: ['x'], ...wrapper }] },
    { name: 'poetry', aliases: ['hatch', 'doppler', 'op'], commands: launch('run') },
    { name: 'brew', commands: [{ name: 'exec', aliases: ['x'], flags: '--formulae= --sandbox= --deny-network', ...wrapper }] },
    {
        name: 'git',
        values: { '-C': directory, '--work-tree': directory },
        commands: [
            ...'blame cat-file describe diff for-each-ref grep log ls-files ls-tree merge-base rev-list rev-parse shortlog show status'.split(' ').map((name) => ({ name, values: { '--output': target }, operands: [words], output: stdout })),
            { name: 'add', operands: [trees] },
            { name: 'rm', operands: [unless(deletes, '-r', '--cached'), unless(when(removals, '-r'), '--cached'), when(files, '--cached')] },
            { name: 'mv', operands: [moves, target] },
            { name: 'clean', operands: toggle({ ...removals, implicit: true }, { roles: [] }, '-n') },
            { name: 'restore', operands: [unless({ ...writes, isRecursive: true }, '--staged'), when({ ...writes, isRecursive: true }, '--worktree'), when(words, '--staged')] },
            { name: 'checkout', operands: [when({ count: 'before' }, '--'), when({ ...writes, isRecursive: true }, '--')] },
            { name: 'apply', operands: [files, unless(inFolder, '--cached', '--check', '--stat', '--numstat', '--summary')], input: file },
            { name: 'commit', values: { '-F': file }, operands: [files] },
            { name: 'clone', operands: [host, { roles: ['create'], count: 'optional' }] },
        ],
        abbreviates: true,
    },
    { name: 'make', flags: '-j|--jobs[=]', values: { '-C': directory, '-f': file }, abbreviates: true },
    { name: 'ninja', flags: '-C= -f= -j=', values: { '-C': directory, '-f': file } },
    { name: 'cmake', flags: '-S= -B= --build= -P= -D=', values: { '-S': file, '-B': folder, '--build': { ...edits, count: 'one', isRecursive: true }, '-P': program } },
    { name: 'ctest', flags: '--test-dir=', values: { '--test-dir': directory } },
    { name: 'cpack', flags: '--config= -B=', values: { '--config': file, '-B': folder } },
    { name: 'clang-format', flags: `${eitherDash('-i -Werror -style=')} --dry-run|-dry-run|--n|-n`, operands: toggle(files, edits, '-i'), input: file, output: unless(stdout, '-i') },
    {
        name: 'clang-tidy',
        flags: eitherDash(
            '-allow-no-checks -dump-config -enable-check-profile -enable-module-headers-parsing -experimental-custom-checks -explain-config -fix -fix-errors -fix-notes -help -help-list -list-checks -quiet -system-headers -use-color -verify-config -version -checks= -config= -config-file= -exclude-header-filter= -export-fixes= -extra-arg= -extra-arg-before= -format-style= -header-filter= -line-filter= -load= -p= -removed-arg= -store-check-profile= -vfsoverlay= -warnings-as-errors=',
        ),
        values: { '--config-file': file, '--export-fixes': target, '--load': file, '-p': file, '--store-check-profile': folder, '--vfsoverlay': file },
        operands: toggle(files, edits, '--fix', '--fix-errors', '--fix-notes'),
    },
    { name: 'gersemi', flags: '-i|--in-place -c|--check --diff', operands: toggle(trees, edits, '-i'), input: file },
    { name: 'rustfmt', flags: '--check --edition= --config-path=', operands: toggle(edits, files, '--check'), input: file, output: stdout },
    { name: 'cargo-fmt', ...cargoFmt },
    { name: 'cargo', commands: [{ name: 'fmt', ...cargoFmt }] },
    { name: 'swiftlint', ...swiftLint, commands: [{ name: 'lint', ...swiftLint }] },
    {
        name: 'ruff',
        inherited: '--cache-dir= --config=',
        commands: [
            { name: 'check', flags: '--fix --fix-only --diff -o|--output-file=', values: { '-o': target }, operands: [unless(trees, '--fix', '--fix-only'), ...toggle({ ...edits, isRecursive: true, when: ['--fix', '--fix-only'] }, trees, '--diff')] },
            { name: 'format', flags: '--check --diff', operands: toggle({ ...edits, isRecursive: true }, trees, '--check', '--diff') },
        ],
    },
    { name: 'ast-grep', aliases: ['sg'], commands: ['run', 'scan'].map((name) => ({ name, flags: `-U|--update-all -i|--interactive${name === 'run' ? ' -p|--pattern= -r|--rewrite=' : ''}`, operands: toggle(trees, edits, '-U', '-i') })) },
    { name: 'pytest', aliases: ['ty'], operands: [trees] },
    { name: 'mypy', aliases: ['refurb'], flags: '--cache-dir= --config-file= --python-version=', operands: [trees] },
    { name: 'vitest', flags: '-c|--config= -r|--root= -t|--testNamePattern= --dir= --exclude= --mode= --project= --repeats= --reporter= --shard=' },
    { name: 'playwright', flags: '-c|--config= -g|--grep= -G|--grep-invert= -j|--workers= --add-reporter= --browser= --global-timeout= --last-failed-file= --max-failures= --output= --project= --repeat-each= --reporter= --retries= --shard= --test-list= --test-list-invert= --timeout= --trace= --tsconfig=' },
    { name: 'analyzeHeadless', flags: '-import= -process= -log= -scriptlog= -scriptPath= -propertiesPath= -preScript= -postScript= -processor= -cspec= -loader= -analysisTimeoutPerFile= -keystore= -max-cpu= -librarySearchPaths=' },
    { name: 'stubgen', flags: '-o|--output=', values: { '-o': folder }, operands: [files] },
    { name: 'tsc', values: { '-p': file, '--outDir': folder }, operands: [files] },
    { name: 'pulumi', values: { '-C': directory, '--cwd': directory } },
    { name: 'nx', flags: '-c|--configuration= -p|--projects= -t|--targets|--target= --skip-sync|--skipSync --only-cache|--onlyCache --only-daemon|--onlyDaemon --only-workspace-data|--onlyWorkspaceData' },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { usageOverrides };
