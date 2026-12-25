import { Record, String } from 'effect';
import type { Usage, UsageFlag } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

const word = {} as const;
const words = { count: 'rest' } as const;
const file = { roles: ['read'] } as const;
const files = { ...file, count: 'rest' } as const;
const trees = { ...files, tree: true } as const;
const copy = { roles: ['read', 'copy'] } as const;
const edits = { roles: ['read', 'write'], count: 'rest' } as const;
const writes = { roles: ['write'], count: 'rest', tree: true } as const;
const deletes = { roles: ['delete'], count: 'rest' } as const;
const removals = { ...deletes, tree: true } as const;
const moves = { roles: ['read', 'delete'], count: 'rest', tree: true } as const;
const target = { roles: ['create', 'write'] } as const;
const targets = { ...target, count: 'rest' } as const;
const folder = { ...target, tree: true } as const;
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
const paths = /\{(?:\/{1,2}|\/?\.)?\}/v;
const replacements = /\{\d*(?:\/{1,2}|\/?\.)\}|\{\d+\}|\{[#%]\}|\{\d*=[\s\S]*?=\}/v;
const placeholders = {
    fd: new RegExp(globalThis.String.raw`(?<literal>${paths.source}(?=\})|\{(?=\{)|\}(?=\}))[{}]|${paths.source}`, 'u'),
    parallel: new RegExp(globalThis.String.raw`\{\}|${replacements.source}`, 'u'),
    plus: /\{\d*(?:\+\/|\+\.{1,3}|\.{2,3}|\/\.{2,3}|##|0[#%]|agrp|argument|argument-1|choose_k|hgrp|host|seq-1|sshlogin|uniq)\}|\{(?::-|:\d|[#%,\/^])[^\}]+\}/v,
} as const;
const wrapper = { operands: [command], interspersed: false } as const;
const findExec = { roles: ['command'], ends: [';', '+'], placeholders: /\{\}/v } as const;
const findOk = { ...findExec, ends: [';'] } as const;
const fdExec = { ...findOk, placeholders: placeholders.fd, appends: true } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Argument = NonNullable<(typeof Usage.Encoded)['input']>;
type Arity = UsageFlag['arity'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const optional = (argument: Argument) => ({ ...argument, count: 'optional' }) as const;
const when = (argument: Argument, ...flags: readonly string[]) => ({ ...argument, when: flags }) as const;
const unless = (argument: Argument, ...flags: readonly string[]) => ({ ...argument, unless: flags }) as const;
const toggle = (argument: Argument, change: Argument, ...flags: readonly string[]) => [unless(argument, ...flags), when({ ...argument, ...change }, ...flags)];
const launch = (...names: readonly string[]) => names.map((name) => ({ name, ...wrapper }));
const flag = <A extends Arity>(spellings: Record.ReadonlyRecord<A, string>, spell: (name: string) => readonly [string, ...string[]] = String.split('|')) => Record.toEntries(spellings).flatMap(([arity, names]) => names.split(' ').map((name) => [arity, ...spell(name)] as const));
const dash = <A extends Arity>(names: Record.ReadonlyRecord<A, string>) => flag(names, (name) => [`--${name}`, `-${name}`]);
const interpret = (codes: readonly string[], ...rest: readonly Argument[]) => ({ operands: [unless(optional(program), ...codes), ...rest], input: unless(code, ...codes), interspersed: false }) as const;
const cargoFmt = { flags: flag({ none: '--check --all', one: '-p|--package --manifest-path --message-format' }), values: { '--manifest-path': file } } as const;
const swiftLint = { flags: flag({ none: '--fix|--autocorrect' }), operands: toggle(trees, edits, '--fix') } as const;
const usageOverrides: readonly (typeof Usage.Encoded)[] = [
    { name: 'cat', operands: [files], input: copy, output: stdout, abbreviates: true },
    { name: 'cp', flags: flag({ none: '-R|-r|--recursive', one: '-t|--target-directory' }), values: { '-t': target }, operands: [...toggle(files, trees, '-R'), unless(target, '-t')], abbreviates: true },
    { name: 'mv', flags: flag({ one: '-t|--target-directory' }), values: { '-t': target }, operands: [moves, unless(target, '-t')], abbreviates: true },
    { name: 'rm', flags: flag({ none: '-R|-r|--recursive' }), operands: toggle(deletes, removals, '-R'), abbreviates: true },
    { name: 'rmdir', operands: [deletes], abbreviates: true },
    { name: 'rsync', aliases: ['ditto'], operands: [trees, word] },
    { name: 'mkdir', operands: [{ roles: ['create'], count: 'rest' }], abbreviates: true },
    { name: 'ln', flags: flag({ none: '-s|--symbolic', one: '-t|--target-directory' }), values: { '-t': target }, operands: [file, files, unless(target, '-t')], abbreviates: true },
    { name: 'touch', values: { '-r': file }, operands: [targets], abbreviates: true },
    { name: 'truncate', operands: [targets], abbreviates: true },
    { name: 'chmod', aliases: ['chown', 'chgrp'], flags: flag({ none: '-R|--recursive' }), operands: [word, ...toggle({ roles: ['write'], count: 'rest' }, writes, '-R')], abbreviates: true },
    { name: 'xattr', operands: [edits] },
    { name: 'ls', flags: flag({ none: '-R|--recursive' }), operands: toggle(files, trees, '-R'), output: stdout, abbreviates: true },
    { name: 'du', operands: [trees], output: stdout, abbreviates: true },
    { name: 'stat', aliases: ['file', 'realpath', 'readlink', 'wait4path'], operands: [files], output: stdout, abbreviates: true },
    { name: 'head', aliases: ['tail', 'wc', 'cut', 'nl', 'shasum', 'sha256sum', 'md5sum', 'md5', 'cksum', 'sum', 'strings', 'od', 'xxd', 'hexdump', 'rev', 'fold', 'paste', 'expand', 'unexpand', 'tac', 'more', 'less'], operands: [files], input: file, output: stdout, abbreviates: true },
    { name: 'sort', flags: flag({ one: '-o|--output' }), values: { '-o': target }, operands: [files], input: file, output: unless(stdout, '-o'), abbreviates: true },
    { name: 'uniq', operands: [optional(file), optional(target)], input: file, output: stdout, abbreviates: true },
    { name: 'tr', operands: [word, optional(word)], input: file, output: stdout, abbreviates: true },
    { name: 'tee', flags: flag({ none: '-a|--append' }), operands: [targets], input: copy, output: stdout, abbreviates: true },
    { name: 'shred', operands: [{ roles: ['write', 'delete'], count: 'rest' }], abbreviates: true },
    { name: 'trash', aliases: ['rimraf'], operands: [removals] },
    { name: 'mktemp', operands: [optional(word)], output: stdout, abbreviates: true },
    { name: 'screencapture', operands: [targets] },
    { name: 'base64', flags: flag({ one: '-i|--input -o|--output' }), values: { '-i': file, '-o': target }, operands: [optional(file)], input: unless(file, '-i'), output: unless(stdout, '-o'), abbreviates: true },
    { name: 'shuf', flags: flag({ none: '-e|--echo', one: '-i|--input-range -n|--head-count -o|--output' }), values: { '-o': target }, operands: [unless(optional(file), '-e', '-i'), when(words, '-e')], input: unless(file, '-e', '-i'), output: unless(stdout, '-o'), abbreviates: true },
    { name: 'sed', flags: flag({ one: '-e|--expression -f|--file' }), values: { '-f': file }, operands: [unless(word, '-e', '-f'), ...toggle(files, edits, '-i', '--in-place')], input: file, output: unless(stdout, '-i', '--in-place'), abbreviates: true },
    { name: 'sd', operands: [word, word, ...toggle(edits, files, '-p')], input: file, output: stdout },
    { name: 'awk', values: { '-f': program }, operands: [unless(code, '-f'), files], input: file, output: stdout },
    { name: 'grep', flags: flag({ none: '-R|-r|--recursive|--dereference-recursive' }), values: { '-f': file }, operands: [unless(word, '-e', '-f'), ...toggle(files, trees, '-R')], input: file, output: stdout, abbreviates: true },
    { name: 'rg', values: { '-f': file }, operands: [unless(word, '-e', '-f', '--files'), trees], input: file, output: stdout },
    { name: 'fd', flags: flag({ rest: '-x|--exec -X|--exec-batch' }), values: { '-x': fdExec, '-X': fdExec }, operands: [optional(word), trees], output: stdout },
    {
        name: 'find',
        flags: flag({ rest: '-exec -execdir -ok -okdir', one: '-name -iname -path -ipath -regex -iregex -type -maxdepth -mindepth -newer -mtime -mmin -size -perm -user -group', none: '-delete -print -print0 -prune -depth -not -a|-and -o|-or' }),
        values: { '-exec': findExec, '-execdir': findExec, '-ok': findOk, '-okdir': findOk, '-newer': file, '-f': { ...file, tree: true } },
        operands: toggle(trees, moves, '-delete'),
        output: stdout,
    },
    { name: 'tar', flags: flag({ none: '-c|--create', one: '-C|--directory' }), values: { '-C': directory }, operands: [when(trees, '-c')], abbreviates: true },
    { name: 'patch', flags: flag({ one: '-i|--input -d|--directory -o|--output' }), values: { '-i': file, '-d': directory, '-o': target }, operands: [optional(edits), optional(file)], input: unless(file, '-i'), abbreviates: true },
    { name: 'curl', values: { '-o': target, '-T': file, '-K': file }, operands: [{ ...host, count: 'rest' }], output: unless(stdout, '-o', '-O') },
    { name: 'ping', operands: [host], output: stdout },
    { name: 'nc', operands: [host, optional(word)], input: file, output: stdout },
    { name: 'ffmpeg', flags: flag({ one: '-i -t' }), values: { '-i': file }, operands: [targets] },
    { name: 'jq', flags: flag({ none: '-n|--null-input' }), values: { '-f': file }, operands: [unless(word, '-f'), files], input: unless(file, '-n'), output: stdout },
    { name: 'yq', flags: flag({ none: '-i|--inplace -n|--null-input', one: '--from-file' }), values: { '--from-file': file }, operands: [unless(word, '--from-file'), ...toggle(files, edits, '-i')], input: unless(file, '-n'), output: unless(stdout, '-i') },
    { name: 'duckdb', aliases: ['sqlite3'], flags: flag({ one: '-c -s -f -cmd -init', none: '-no-stdin' }), values: { '-c': code, '-s': code, '-cmd': code, '-f': program, '-init': program }, operands: [optional(edits), { ...code, count: 'rest' }], input: unless(code, '-c', '-s', '-f', '-no-stdin'), output: stdout },
    { name: 'hyperfine', flags: flag({ none: '-S -N', one: '--shell' }), values: { '-p': script, '-s': script, '-c': script, '-C': script, '--export-json': target }, output: stdout },
    { name: 'printf', flags: flag({ one: '-v' }), values: { '-v': variable }, operands: [words], output: unless(stdout, '-v') },
    { name: 'print', flags: flag({ none: '-a -b -c -D -e -i -l -m -n -N -o -O -p -P -r -R -s -S -z', one: '-C -f -u -v -x -X' }), values: { '-v': variable }, operands: [words], output: unless(stdout, '-v') },
    { name: 'test', aliases: ['['], flags: flag({ one: '-v' }), values: { '-v': variable } },
    { name: 'declare', aliases: ['typeset', 'local', 'export', 'readonly'], flags: flag({ none: '-a -A -E -f -F -g -h -H -i -I -k -l -L -m -n -p -r -R -t -T -u -U -W -x -z -Z' }), operands: toggle(words, variables, '-a', '-A', '-i', '-n') },
    { name: 'integer', aliases: ['float'], operands: [variables] },
    { name: 'echo', operands: [words], output: stdout },
    { name: 'read', flags: flag({ one: '-t -p -d -n -u -a', none: '-r' }), values: { '-a': variable }, operands: [variables], input: file },
    { name: 'mapfile', aliases: ['readarray'], flags: flag({ one: '-d -n -O -s -u -C -c', none: '-t' }), operands: [optional(variable)], input: file },
    { name: 'getopts', operands: [word, variable, words] },
    { name: 'wait', flags: flag({ one: '-p', none: '-f -n' }), values: { '-p': variable }, operands: [words] },
    { name: 'vared', operands: [variable] },
    { name: 'strftime', flags: flag({ one: '-s', none: '-n -q -r' }), values: { '-s': variable }, operands: [words] },
    { name: 'zparseopts', flags: flag({ one: '-a -A', none: '-D -E -F -K -M' }), values: { '-a': variable, '-A': variable }, operands: [words] },
    { name: 'sleep', operands: [words] },
    { name: 'eval', operands: [scripts] },
    { name: 'source', aliases: ['.'], operands: [program, words], interspersed: false },
    {
        name: 'sh',
        aliases: ['bash', 'zsh', 'dash', 'ksh', 'mksh'],
        flags: flag({ none: '-c -s -i -e -u -x -n --version --help -l|--login -v|--verbose', one: '-o' }),
        operands: [when(shell, '-c'), when(optional(word), '-c'), unless(optional(program), '-c', '-s', '--version', '--help'), words],
        input: unless(shell, '-c', '--version', '--help'),
        interspersed: false,
    },
    { name: 'python', aliases: ['python3'], flags: flag({ rest: '-c -m' }), values: { '-c': code }, ...interpret(['-c', '-m'], words) },
    { name: 'node', aliases: ['tsx'], flags: flag({ one: '-e|--eval -p|--print' }), values: { '-e': code, '-p': code }, ...interpret(['-e', '-p'], words) },
    { name: 'perl', aliases: ['ruby'], flags: flag({ one: '-e -E', optional: '-i' }), values: { '-e': code, '-E': code }, ...interpret(['-e', '-E'], ...toggle(files, edits, '-i')) },
    { name: 'osascript', values: { '-e': code }, ...interpret(['-e'], words) },
    { name: 'Blender', aliases: ['blender'], flags: flag({ one: '-P|--python --python-expr', none: '-b|--background' }), values: { '-P': program, '--python-expr': code }, operands: [optional(edits)] },
    { name: 'ssh', values: { '-l': user, '-J': host, '-F': file, '-i': file }, operands: [host, scripts], input: unless(shell, '-n', '-f', '-N', '-O', '-G', '-V', '-Q'), output: stdout, interspersed: false },
    {
        name: 'docker',
        commands: [
            { name: 'exec', values: { '-w': directory, '-u': user, '-e': assignment }, operands: [container, command], interspersed: false },
            { name: 'run', flags: flag({ one: '-w|--workdir -u|--user -e|--env -v|--volume', none: '--rm' }), values: { '-w': directory, '-u': user, '-e': assignment }, operands: [container, command], interspersed: false },
        ],
    },
    { name: 'kubectl', commands: [{ name: 'exec', values: { '-c': container }, operands: [container, command] }] },
    { name: 'sudo', values: { '-u': user, '-D': directory }, operands: [unless(command, '-s', '-i', '-e', '-l'), when(scripts, '-s', '-i'), when(edits, '-e')], interspersed: false },
    { name: 'doas', values: { '-u': user, '-C': file }, operands: [unless(command, '-s')], interspersed: false },
    { name: 'env', flags: flag({ none: '-i|--ignore-environment', one: '-u|--unset -C|--chdir -S|--split-string' }), values: { '-i': unset, '-u': unset, '-C': directory }, operands: [{ ...assignment, count: 'rest' }, command], interspersed: false },
    { name: 'xargs', values: { '-I': placeholder, '-J': placeholder, '-a': file }, operands: toggle({ ...command, appends: true }, { appends: false }, '-I'), interspersed: false, input: { roles: ['command'], unless: ['-a'] } },
    {
        name: 'parallel',
        flags: flag({ one: '-j|--jobs|-P|--max-procs -I', none: '--plus' }),
        values: { '-I': placeholder, '--plus': { ...placeholder, placeholders: placeholders.plus } },
        operands: toggle({ ...command, placeholders: placeholders.parallel, appends: true }, { placeholders: replacements }, '-I'),
        interspersed: false,
        input: { roles: ['command'] },
    },
    { name: 'watch', operands: toggle(scripts, command, '-x'), interspersed: false },
    { name: 'timeout', operands: [word, command], interspersed: false },
    { name: 'nohup', aliases: ['setsid', 'builtin', 'noglob', 'nocorrect', 'caffeinate', 'nice'], ...wrapper },
    { name: 'arch', flags: flag({ one: '-arch', none: '-i386 -x86_64 -x86_64h -arm64 -arm64e' }), ...wrapper },
    { name: 'stdbuf', flags: flag({ one: '-i|--input -o|--output -e|--error' }), ...wrapper },
    { name: 'time', flags: flag({ one: '-o|--output', none: '-a|--append -p -l -h' }), values: { '-o': target }, ...wrapper },
    { name: 'exec', flags: flag({ none: '-c -l', one: '-a' }), ...wrapper },
    { name: 'command', flags: flag({ none: '-p -v -V' }), operands: toggle(command, { roles: [] }, '-v', '-V'), interspersed: false },
    { name: 'lockf', flags: flag({ one: '-t', none: '-k -n -s' }), operands: [target, command], interspersed: false },
    {
        name: 'xcodebuild',
        flags: flag({
            none: '-alltargets -allowProvisioningDeviceRegistration -allowProvisioningUpdates -checkFirstLaunchStatus -checkForNewerComponents -create-xcframework -disable-concurrent-destination-testing -disableAutomaticPackageResolution -disablePackageRepositoryCache -downloadAllPlatforms -enumerate-tests -exportArchive -exportLocalizations -exportNotarizedApp -help -hideShellScriptEnvironment -importLocalizations -includeScreenshots -json -license -list -mergeImport -onlyUsePackageVersionsFromResolvedFile -parallelize-tests-among-destinations -parallelizeTargets -prepareDeviceSupport -quiet -resolvePackageDependencies -retry-tests-on-failure -run-tests-until-failure -runFirstLaunch -showBuildSettings -showBuildSettingsForIndex -showBuildTimingSummary -showTestPlans -showdestinations -showsdks -skipMacroValidation -skipPackagePluginValidation -skipPackageSignatureValidation -skipPackageUpdates -skipUnavailableActions -usage -verbose -version',
            one: '-arch -architecture -architectureVariant -archivePath -authenticationKeyID -authenticationKeyIssuerID -authenticationKeyPath -buildVersion -clonedSourcePackagesDirPath -codesizeProfileOutputDir -collect-test-diagnostics -configuration -convert-project -default-test-execution-time-allowance -defaultLanguage -defaultPackageRegistryURL -deleteComponent -derivedDataPath -destination -destination-timeout -downloadComponent -downloadPlatform -enableAddressSanitizer -enableCodeCoverage -enableCodesizeProfile -enablePerformanceTestsDiagnostics -enableThreadSanitizer -enableUndefinedBehaviorSanitizer -exportLanguage -exportOptionsPlist -exportPath -find-executable -find-library -framework -headers -importComponent -importPath -importPlatform -jobs -library -localizationPath -maximum-concurrent-test-device-destinations -maximum-concurrent-test-simulator-destinations -maximum-parallel-testing-workers -maximum-test-execution-time-allowance -modelCode -only-test-configuration -only-testing -osVersion -output -packageAuthorizationProvider -packageCachePath -packageDependencySCMToRegistryTransformation -packageFingerprintPolicy -packageSigningEntityPolicy -parallel-testing-enabled -parallel-testing-worker-count -platform -project -resultBundlePath -resultBundleVersion -resultStreamPath -scheme -scmProvider -sdk -showComponent -skip-test-configuration -skip-testing -target -test-enumeration-format -test-enumeration-output-path -test-enumeration-style -test-iterations -test-repetition-relaunch-enabled -test-timeouts-enabled -testLanguage -testPlan -testProductsPath -testRegion -toolchain -workspace -xcconfig -xctestrun',
        }),
        values: { '-derivedDataPath': folder, '-project': file, '-workspace': file, '-xcconfig': file },
    },
    { name: 'xcrun', flags: [...dash({ one: 'sdk toolchain' }), ...flag({ none: '-f|--find|-find -r|--run|-run -l|--log|-log -n|--no-cache|-no-cache -k|--kill-cache|-kill-cache -v|--verbose|-verbose' })], operands: toggle(command, { roles: [] }, '-f'), interspersed: false },
    { name: 'npx', flags: flag({ one: '-p|--package -c|--call', none: '-y|--yes' }), values: { '-c': script }, operands: [unless(command, '-c')], interspersed: false },
    { name: 'uvx', flags: flag({ one: '--from -w|--with -p|--python' }), ...wrapper },
    { name: 'uv', commands: [...launch('run'), { name: 'tool', commands: launch('run') }] },
    { name: 'pnpm', commands: launch('exec', 'dlx') },
    { name: 'npm', commands: [{ name: 'exec', aliases: ['x'], ...wrapper }] },
    { name: 'poetry', aliases: ['hatch', 'doppler', 'op'], commands: launch('run') },
    { name: 'brew', commands: [{ name: 'exec', aliases: ['x'], flags: flag({ one: '--formulae --sandbox', none: '--deny-network' }), ...wrapper }] },
    {
        name: 'git',
        values: { '-C': directory, '--git-dir': directory, '--work-tree': directory },
        commands: [
            { name: 'add', operands: [trees] },
            { name: 'rm', operands: [unless(deletes, '-r', '--cached'), unless(when(removals, '-r'), '--cached'), when(files, '--cached')] },
            { name: 'mv', operands: [moves, target] },
            { name: 'clean', operands: [removals] },
            { name: 'restore', operands: [writes] },
            { name: 'checkout', operands: [optional(word), writes] },
            { name: 'apply', operands: [files], input: file },
            { name: 'commit', values: { '-F': file } },
            { name: 'clone', operands: [host, { roles: ['create'], count: 'optional' }] },
        ],
        abbreviates: true,
    },
    { name: 'make', flags: flag({ optional: '-j|--jobs' }), values: { '-C': directory, '-f': file }, operands: [words], abbreviates: true },
    { name: 'ninja', flags: flag({ one: '-C -f -j' }), values: { '-C': directory, '-f': file }, operands: [words] },
    { name: 'cmake', flags: flag({ one: '-S -B --build -P -D' }), values: { '-S': file, '-B': folder, '--build': { ...edits, count: 'one', tree: true }, '-P': program } },
    { name: 'ctest', flags: flag({ one: '--test-dir' }), values: { '--test-dir': directory } },
    { name: 'cpack', flags: flag({ one: '--config -B' }), values: { '--config': file, '-B': folder } },
    { name: 'clang-format', flags: [...dash({ none: 'i Werror', one: 'style' }), ...flag({ none: '--dry-run|-dry-run|--n|-n' })], operands: toggle(files, edits, '-i'), input: file, output: unless(stdout, '-i') },
    {
        name: 'clang-tidy',
        flags: dash({
            none: 'allow-no-checks dump-config enable-check-profile enable-module-headers-parsing experimental-custom-checks explain-config fix fix-errors fix-notes help help-list list-checks quiet system-headers use-color verify-config version',
            one: 'checks config config-file exclude-header-filter export-fixes extra-arg extra-arg-before format-style header-filter line-filter load p removed-arg store-check-profile vfsoverlay warnings-as-errors',
        }),
        values: { '--config-file': file, '--export-fixes': target, '--load': file, '-p': file, '--store-check-profile': folder, '--vfsoverlay': file },
        operands: toggle(files, edits, '--fix', '--fix-errors', '--fix-notes'),
    },
    { name: 'gersemi', flags: flag({ none: '-i|--in-place -c|--check --diff' }), operands: toggle(trees, edits, '-i'), input: file },
    { name: 'rustfmt', flags: flag({ none: '--check', one: '--edition --config-path' }), operands: toggle(edits, files, '--check'), input: file, output: stdout },
    { name: 'cargo-fmt', ...cargoFmt },
    { name: 'cargo', commands: [{ name: 'fmt', ...cargoFmt }] },
    { name: 'swiftlint', ...swiftLint, commands: [{ name: 'lint', ...swiftLint }] },
    {
        name: 'ruff',
        inherited: flag({ one: '--cache-dir --config' }),
        commands: [
            { name: 'check', flags: flag({ none: '--fix --fix-only --diff', one: '-o|--output-file' }), values: { '-o': target }, operands: [unless(trees, '--fix', '--fix-only'), ...toggle({ ...edits, tree: true, when: ['--fix', '--fix-only'] }, trees, '--diff')] },
            { name: 'format', flags: flag({ none: '--check --diff' }), operands: toggle({ ...edits, tree: true }, trees, '--check', '--diff') },
        ],
    },
    {
        name: 'ast-grep',
        aliases: ['sg'],
        commands: [
            { name: 'run', flags: flag({ one: '-p|--pattern -r|--rewrite', none: '-U|--update-all -i|--interactive' }), operands: toggle(trees, edits, '-U', '-i') },
            { name: 'scan', flags: flag({ none: '-U|--update-all -i|--interactive' }), operands: toggle(trees, edits, '-U', '-i') },
        ],
    },
    { name: 'pytest', aliases: ['ty'], operands: [trees] },
    { name: 'mypy', aliases: ['refurb'], flags: flag({ one: '--cache-dir --config-file --python-version' }), operands: [trees] },
    { name: 'vitest', flags: flag({ one: '-c|--config -r|--root -t|--testNamePattern --dir --exclude --mode --project --repeats --reporter --shard' }) },
    { name: 'playwright', flags: flag({ one: '-c|--config -g|--grep -G|--grep-invert -j|--workers --add-reporter --browser --global-timeout --last-failed-file --max-failures --output --project --repeat-each --reporter --retries --shard --test-list --test-list-invert --timeout --trace --tsconfig' }) },
    { name: 'analyzeHeadless', flags: flag({ one: '-import -process -log -scriptlog -scriptPath -propertiesPath -preScript -postScript -processor -cspec -loader -analysisTimeoutPerFile -keystore -max-cpu -librarySearchPaths' }) },
    { name: 'stubgen', flags: flag({ one: '-o|--output' }), values: { '-o': folder }, operands: [files] },
    { name: 'tsc', values: { '-p': file, '--outDir': folder }, operands: [files] },
    { name: 'pulumi', values: { '-C': directory, '--cwd': directory } },
    { name: 'nx', flags: flag({ one: '-c|--configuration -p|--projects -t|--targets|--target', none: '--skip-sync|--skipSync --only-cache|--onlyCache --only-daemon|--onlyDaemon --only-workspace-data|--onlyWorkspaceData' }) },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { usageOverrides };
