import { assert, layer } from '@effect/vitest';
import type { Field } from '@rasm/shell/evaluation/field';
import type { Origin } from '@rasm/shell/evaluation/origin';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Arbitrary, Array, Effect, FileSystem, Match, Number, Option, Path, PlatformError, Predicate, Ref, Schema, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const printers = (origin: Origin): readonly string[] =>
    Match.value(origin).pipe(
        Match.tag('Substitution', ({ programs }) => programs),
        Match.tag('Variable', ({ origins }) => [...origins].flatMap(printers)),
        Match.orElse(() => []),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const analyzeBesideRun = Effect.fnUntraced(function* (program: string, source: string, { startup, cwd }: { readonly startup?: string | undefined; readonly cwd?: string } = {}) {
    const [shell, installedShell, { start }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
    const { dialect, environment } = yield* start(program, { startup });
    const script = yield* shell.parse(source, { dialect, cwd: cwd ?? installedShell.workspace });
    const [invocations, { records }] = yield* Effect.all([script.invocations, installedShell.run(script.argv(), environment, cwd ?? installedShell.workspace)]);
    const calls = invocations.filter((invocation) => invocation.runs('rec'));
    return { invocations, calls, records, unmatched: (candidates = invocations, files: ReadonlyMap<string, string> = new Map()) => installedShell.findUnmatched(records, { candidates, invocations, files }) };
});
const statement = Arbitrary.schema(
    Schema.Literals([
        'x=a',
        'x="b c"',
        'x+=z',
        'x=$1',
        'unset x',
        'a=(p "q r")',
        'a+=(s)',
        'a+=t',
        'a[1]=u',
        'i=$((i+1))',
        '((i+=2))',
        'set -- a "b c" d',
        'shift',
        'cd dir',
        'cd ..',
        'break',
        'continue',
        'break 2',
        'continue 2',
        'x=p h "$x"',
        `x=m eval 'rec "$x"; y=$x'`,
        'rec "$?" "$y"',
        'readonly i',
        'local y=k',
        'return 1',
        'return',
        'exit 3',
        'set -e',
        'set +e',
        'set -f',
        'export x',
        'false',
        ': "${x:=new}"',
        'x=$(echo s)',
        'printf -v x "%s-%s" 1 "$i"',
        'read -r x y <<< "1 2"',
        'mapfile -t a <<< "m n"',
        `eval 'x=e; rec "$x"'`,
        `x=o /bin/sh -c 'rec "$x" "$0"'`,
        'h "$x"',
        'rec "$x" $x "${x:-d}" "${x#a}"',
        'rec "${a[@]}" "${a[1]}" "${#a[@]}"',
        'rec "$i" "$#" "$1"',
        'rec "$@" *.txt',
    ]),
);
const condition = Schema.Literals(['true', 'false', '[ "$x" = a ]', '[[ $x == b* ]]', '! [ -n "$x" ]', '[ "$i" -gt 1 ]', '((i > 1))', 'test "$#" -eq 2', '[ -e a.txt ]', 'h q']);
const compound = (inner: Arbitrary.Arbitrary<string>) =>
    Arbitrary.map(
        Arbitrary.all([Arbitrary.schema(Schema.Literals(['if', 'for', 'count', 'while', 'subshell', 'block', 'function', 'case', 'list', 'plain'])), Arbitrary.schema(condition), Arbitrary.array(inner, { minLength: 1, maxLength: 3 }), Arbitrary.array(inner, { minLength: 1, maxLength: 2 })]),
        ([form, tested, first, second]) => {
            const body = first.join('; ');
            const other = second.join('; ');
            return {
                if: `if ${tested}; then ${body}; else ${other}; fi`,
                for: `for x in a "b c" $x; do ${body}; done && rec ended || rec failed`,
                count: `for ((; j<3; j++)); do ${body}; done`,
                while: `while [ $n -lt 3 ]; do n=$((n+1)); ${body}; done && rec ended || rec failed`,
                subshell: `( ${body} )`,
                block: `{ ${body}; } && { ${other}; }`,
                function: `f() { local x=l y="$x"; ${body}; rec "$y"; }; f p "$x"`,
                case: `case $x in a) ${body} ;; b*) ${other} ;; esac`,
                list: `${tested} && { ${body}; } || { ${other}; }`,
                plain: body,
            }[form];
        },
    );
const scripts = statement.pipe(
    compound,
    compound,
    (part) => Arbitrary.array(part, { minLength: 1, maxLength: 3 }),
    Arbitrary.map((parts) => parts.join('\n')),
);

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('analyze', (it) => {
    it.effect.each<{ readonly shell: string; readonly source: string; readonly startup?: string }>([
        { shell: 'bash', source: 'x=/safe; y=/safe; for i in 1 2 3; do rec -rf "$y"; y=$x; x=/; done' },
        { shell: 'bash', source: 'cd /tmp && rec a; if false; then rec no; else rec yes; fi; case x in x) rec case;; *) rec other;; esac' },
        { shell: 'bash', source: 'command cd dir && rec in; builtin cd ..; rec out' },
        { shell: 'zsh', startup: `alias ll='rec -l' quiet='rec q'; alias -g G=mid; alias -s txt=rec`, source: 'll a\nquiet G\nx.txt' },
        { shell: 'zsh', startup: `alias rec='rec -x'`, source: 'rec a' },
        { shell: 'bash', source: `x=1; export y=2; z=3 /bin/sh -c 'rec "$x" "$y" "$z" "$0" "$1"' zero one` },
        { shell: 'zsh', source: `/bin/sh -c 'x="a b"; rec $x'; x="a b"; rec $x` },
        { shell: 'bash', source: 'f() { local v=in; rec "$1" "$v"; }; v=out; f a; rec "$v"' },
        { shell: 'bash', source: 'f() { rec f; }; g() { rec g; }; h() { rec h; }; h=1; unset -f f; unset g h; f; g; h; unset h; h; rec end' },
        { shell: 'bash', source: 'f() { export X=in; local L=in; }; L=out; f; rec "$X" "$L"' },
        { shell: 'bash', source: 'x=1; f() { local x; rec "$x"; local -a l; l+=(z); rec "${l[@]}"; }; f; rec "$x"' },
        { shell: 'zsh', source: 'x=1; f() { local x y=3; rec "$x" $y; }; f; rec "$x" "$y"' },
        ...['bash', 'zsh', 'dash'].map((shell) => ({ shell, source: 'x=0; f() { local x=1 y=$x; rec "$x" "$y"; x=2; }; f; export x=3 z=$x; rec "$x" "$z"; none=; x=4 $none; rec "$x"' })),
        ...['bash', 'zsh', 'dash'].map((shell) => ({ shell, source: 'f() { return 3; }; f; rec "$?"; for q in 1 2; do false; done || rec last; for q in 1; do false; continue; done && rec continued; i=0; while [ "$i" -lt 2 ]; do i=$((i+1)); false; done || rec looped; case a in a) false;; esac || rec chosen' })),
        { shell: 'bash', source: 'case a in a) false ;& esac || rec fallen; case a in a) false ;;& b) rec no;; esac || rec resumed; [ ! -n "" ] && rec negated; x=; [[ -v x && ! -v nope && ! -o errexit ]] && rec set; [ "$nope" ] && rec no; [ 010 -eq 10 ] && rec decimal' },
        { shell: 'dash', source: 'x=1; f() { local x; rec "$x"; }; f; export Y=2; readonly Z=3; rec "$Y" "$Z"' },
        { shell: 'bash', source: 'printf -v x "%s-%s" a b; rec "$x"; unset x; rec "${x-gone}"' },
        { shell: 'bash', source: 'set -- red green blue; shift 2; rec "$@"; shift 2 || rec "$@"; shift && rec "$#"; set r s; rec "$@"' },
        { shell: 'bash', source: 'a=(1 "b c" ""); a+=(d); rec "${a[@]}"; rec "${a[1]}" "${a[9]-none}" "${#a[@]}" "$a"; rec "${a[@]:1:2}" "${a[*]}"' },
        { shell: 'bash', source: 'a=(1 2 3); a+=x; rec "${a[@]}"; a=y; a[3]=z; a[1]+=w; rec "${a[@]}"' },
        { shell: 'zsh', source: 'a=(1 2 3); a+=x; a[2]=t; rec $a "${a[1]}"; a=y; rec "$a"; typeset -a e; rec "${e[@]}" "${u[@]}"' },
        { shell: 'bash', source: 'cat -n <<< "rec no" > dir/s.sh; /bin/sh dir/s.sh; rec end' },
        { shell: 'bash', source: 'files=(x "y z"); for f in "${files[@]}"; do rec "$f"; done; rec "$f"' },
        { shell: 'bash', source: 'for ((i=0; i<3; i++)); do rec "$i"; done; rec "end $i"' },
        { shell: 'bash', source: 'i=0; while [ "$i" -lt 2 ]; do rec "$i"; i=$((i+1)); done && rec after; until ((i == 0)); do ((i--)); rec "$i"; done' },
        { shell: 'bash', source: 'while true; do n=x$n; rec "$n"; [ "$n" = xxx ] && break; done; rec done' },
        { shell: 'bash', source: 'while false; do rec no; done && rec yes' },
        { shell: 'bash', source: 'until true; do rec no; done; rec yes' },
        { shell: 'zsh', source: 'repeat 2 do rec repeated; done' },
        { shell: 'zsh', source: 'for a b in 1 2 3; do rec "$a" "$b"; done; rec "$a" "$b"' },
        { shell: 'bash', source: 'for n in first second; do rec "$n"; break; rec no; done; rec done' },
        { shell: 'bash', source: 'for n in first second; do rec "$n"; continue; rec no; done; rec done' },
        ...['bash', 'zsh', 'dash'].flatMap((shell) => [
            { shell, source: 'x=1; for a in 1 2; do for b in 1 2; do break 2; done; x=2; done; rec "$x$a$b"; for a in 1 2; do while :; do continue 5; done; x=3; done; rec "$x$a"; for a in 1 2; do while break 2; do :; done; rec no; done; rec "$a"' },
            { shell, source: 'f() { rec "$x"; x=3; }; x=9; x=1 f; rec "$x"; unset y; y=2 f; rec "${y-unset}"; x=1 true; x=4 cd dir; rec "$x"; f() { x=5 g; rec "$x"; }; g() { rec "$x"; x=6; }; f' },
            { shell, source: 'false; for q in 1 2; do rec "$?"; false; done; case a in a) rec "$?"; esac; false; case a in b) ;; esac; rec "$?"; ! true; rec "$?"; f() { return; }; false; f; rec "$?"' },
            { shell, source: 'readonly r=1; (r=2; rec no); rec "$r"; r=2; rec no' },
            { shell, source: 'f() { local x=$1 y=~; export X=$1; readonly z=$1; rec "$x" "$X" "$z"; [ "$y" = "~" ] || rec home; }; f "b c"; [ a = b ] || if false; then rec no; else rec "$?"; fi' },
        ]),
        { shell: 'dash', source: 'x=9; x=1 eval \'rec "$x"; x=2\'; rec "$x"; x=3 :; rec "$x"; for x in 1 2; do ( break; rec no ); rec "$x"; done; ( shift 9; rec no ) || rec shifted; local x=5; rec no' },
        { shell: 'bash', source: 'x=9; x=1 eval \'rec "$x"; x=2\'; rec "$x"; local x=3 || rec "$x"; local -a l=(z); rec "${l[0]}"; f() { local x=4; local x; rec "$x"; }; f; readonly r=1; r=2 true; f() { local r=3; rec "$r"; }; f; ((r++)) || rec "$r"' },
        { shell: 'bash', source: 'f() { break; rec in; }; for x in 1 2; do f; ( break; rec sub ); rec "$x"; done; break; rec end' },
        { shell: 'zsh', source: 'f() { break; rec no; }; for x in 1 2; do rec "$x"; f; rec no; done; true; ( continue ) || rec end' },
        { shell: 'bash', source: 'case a in a) rec first ;& b) rec second ;; esac' },
        { shell: 'bash', source: 'case a in a) rec first ;;& b) rec no ;; a) rec matched ;; esac' },
        { shell: 'bash', source: 'x=a; if [ "$x" = b ]; then rec no; else rec yes; fi; [[ $x == a* && -n $x ]] && rec match; [[ -z $x || $x != a ]] || rec neither' },
        { shell: 'zsh', source: 'i=3; [[ $i -le 3 ]] && rec le; [[ i -gt 3 ]] && rec gt; [ "$i" -ge 4 ] || rec under; test -n "" || rec empty' },
        { shell: 'bash', source: '((j=5, j>9)) || rec "$j"; let k=2+3 k==5 && rec "$k"; ((1/0)) || rec refused; ((unset)) || rec zero' },
        { shell: 'zsh', source: '{ rec tried; } always { rec cleanup; }' },
        { shell: 'bash', source: 'f() { rec inside; return; rec no; }; f; rec outside; exit; rec no' },
        { shell: 'bash', source: 'f() { return 1; }; f && rec no; g() { return 0; }; g || rec no; (exit 3) && rec no; (exit 0) || rec no; return 1; rec end' },
        { shell: 'bash', source: `printf '[ -e none ] && /bin/sh dir/again.sh; rec once' > dir/again.sh; /bin/sh dir/again.sh` },
        { shell: 'bash', source: '( exec rec replaced; rec no ); rec after' },
        { shell: 'bash', source: 'set -euo pipefail; false && rec no; ! { false; rec one; }; (exit 1) || rec two; false | true; rec no' },
        { shell: 'dash', source: 'set -e; f() { false; rec in; }; f || :; rec b; f; rec no' },
        { shell: 'bash', source: 'set -u; rec a; rec "$nope"; rec no' },
        { shell: 'bash', source: `/bin/sh -euc 'rec a; false; rec no'; rec b` },
        { shell: 'bash', startup: 'set -o pipefail', source: 'false | true || rec recovered; set +o pipefail; false | true || rec no' },
        { shell: 'zsh', source: 'x="a b"; setopt SH_WORD_SPLIT; rec $x; unsetopt shwordsplit; rec $x; set -F; rec /*; setopt no_equals; rec =rec' },
        { shell: 'bash', source: 'set -f; rec /*; set +f; set -o noglob; rec /et*; shopt -u extglob; rec *' },
    ])(
        'states each call $shell makes for $source, and no other',
        Effect.fnUntraced(function* ({ shell, source, startup }) {
            const { workspace } = yield* InstalledShell;
            const cwd = yield* FileSystem.FileSystem.use((fs) => fs.realPath(workspace));
            const { calls, records } = yield* analyzeBesideRun(shell, source, { startup, cwd });
            assert.isNotEmpty(records);
            assert.deepStrictEqual(Array.dedupe(calls.map((call) => ({ cwd: Option.getOrNull(call.cwd), args: Option.getOrNull(call.args) }))), Array.dedupe(records.map(Struct.pick(['cwd', 'args']))));
        }),
    );

    it.effect.each<{ readonly shell: string; readonly source: string | ((paths: { readonly file: string; readonly dir: string }) => string); readonly wrapper?: string; readonly printers?: readonly string[] }>([
        { shell: 'bash', source: 'eval "rec ev"; rec $(rec inner) | rec piped', printers: ['rec'] },
        { shell: 'zsh', source: 'echo 1 | read v; rec "$v"' },
        { shell: 'bash', source: '/usr/bin/env X=1 rec env', wrapper: 'env' },
        { shell: 'bash', source: `/bin/sh -c 'rec nested; rec "two words"'`, wrapper: 'sh' },
        { shell: 'zsh', source: `ssh host 'rec remote'`, wrapper: 'ssh' },
        ...['ssh -p 22 h rec "a b" c', 'ssh h -p 22 rec b', 'ssh h -- rec c', 'ssh h rec -l x -p', 'ssh -- h rec d', `cd /; ssh -4 h 'cd /usr && rec "$PWD"'`, `export Y=1; ssh h 'rec "<$Y>"'`].map((source) => ({ shell: 'bash', source, wrapper: 'ssh' })),
        { shell: 'bash', source: `/bin/sh <<'EOF'\nrec heredoc\nEOF`, wrapper: 'sh' },
        { shell: 'bash', source: `/usr/bin/env /bin/sh -c 'rec deep'`, wrapper: 'sh' },
        { shell: 'bash', source: 'find . -maxdepth 0 -exec rec found {} +', wrapper: 'find' },
        { shell: 'bash', source: ({ file }) => `/bin/sh ${file} one`, wrapper: 'sourced' },
        { shell: 'bash', source: ({ dir }) => `cat > ${dir}/w.sh <<'EOF'\nrec written "$1"\nEOF\n/bin/sh ${dir}/w.sh two`, wrapper: 'w.sh' },
        { shell: 'bash', source: ({ dir }) => `printf '%s %s\\n' rec printed > ${dir}/p.sh && /bin/sh ${dir}/p.sh`, wrapper: 'p.sh' },
        { shell: 'bash', source: ({ file }) => `f() { . ${file} one; rec "$v" "$1"; }; f a` },
        { shell: 'bash', source: 'echo p | { rec sorted | rec head; } | rec count' },
        { shell: 'bash', source: ({ file }) => `rec h <<'EOF'\nhd\nEOF\nrec f < ${file}; rec n < /dev/null; { rec g; } < ${file}; while rec w; do break; done <<< 'ws'; rec bg & wait` },
        { shell: 'bash', source: 'T=$(rec made); for d in "$T"; do f() { local u="$1"; export E="$u"; rec "$u" "$E"; }; f "$d"; done', printers: ['rec'] },
        { shell: 'bash', source: ({ file }) => `f() { rec fn; }; f <<< 'fs'; rec $(rec sub) <<< 'x'; if rec c <<< 'ci'; then rec t; fi < ${file}; case a in a) rec arm;; esac <<< 'ca'; /bin/sh -c 'rec inner' <<< 'ns'`, printers: ['rec'] },
        { shell: 'bash', source: 'if [ -e a.txt ]; then x=a; else x=b; fi; export y=$x; case $x in a) rec A "$y";; b) rec B "$y";; esac' },
        { shell: 'bash', source: 'if [ -e none ]; then x=a; else x=b; fi; export y=$x; case $x in a) rec A "$y";; b) rec B "$y";; esac' },
        { shell: 'bash', source: 'if [ -e a.txt ]; then set -f; fi; rec *.txt' },
        { shell: 'bash', source: 'if [ -e none ]; then set -f; fi; rec *.txt' },
        { shell: 'bash', source: 'case .. in *.) rec dots;; esac; [ -e none ] && x=1; x=$(false) || rec yes' },
        { shell: 'bash', source: 'a=(p); : "${a[1]:=x}"; rec "${a[1]}" end' },
        { shell: 'bash', source: 'b=(p); ((b[0]=5)); rec "${b[0]}" end' },
        { shell: 'bash', source: 'c=(p); c[2]=z; rec "${c[1]-none}" end' },
        { shell: 'bash', source: "rec tabbed <<-EOF\n\t\tone\n\ttwo\n\tEOF\n/bin/sh <<-'EOF' >&2\n\trec nested\n\tEOF\nrec err >&2 <<< fed" },
        { shell: 'bash', source: 'select x in p q; do rec "$x" < /dev/null; break; done <<< 2' },
        { shell: 'bash', source: `echo one | rec a; /bin/sh -c 'echo two | rec b'` },
        { shell: 'bash', source: 'mapfile -t f <<< "a b"; rec "${f[@]}"; while getopts ab: o -b v; do rec "$o" "$OPTARG"; done; IFS=, read -r p q <<< "1,2"; rec "$p" "$q"' },
        { shell: 'bash', source: 'shopt -s nocasematch; case A in a) rec ci;; *) rec cs;; esac; [[ xAy == *a* ]] && rec glob; declare -u U=abc; declare -i n=1+1; rec "$U" "$n"' },
    ])(
        '$shell fits each call of $source inside "$wrapper" into what the analysis leaves open',
        Effect.fnUntraced(function* ({ shell, source, wrapper, printers: expected = [] }) {
            const [installedShell, path] = yield* Effect.all([InstalledShell, Path.Path]);
            const body = 'v=sourced\nrec file "$1" "$0"\n';
            const file = yield* installedShell.write('sourced', body);
            const { invocations, records, unmatched } = yield* analyzeBesideRun(shell, Predicate.isFunction(source) ? source({ file, dir: path.dirname(file) }) : source);
            const candidates = invocations.filter(({ contexts: [closest] }) => wrapper === undefined || (closest?._tag === 'Wrapper' && closest.name === wrapper) || (closest?._tag === 'File' && closest.path.endsWith(`/${wrapper}`)));
            const printed = Array.dedupe(candidates.flatMap(({ words }) => words.flatMap(({ field }) => field.pieces.flatMap((piece) => (piece._tag === 'Unknown' ? [...piece.origins].flatMap(printers) : [])))));
            assert.isNotEmpty(records);
            assert.deepStrictEqual(candidates.filter(({ host, cwd }) => host._tag === 'Local' && Option.isNone(cwd)).map(Struct.get('label')), []);
            assert.deepStrictEqual(unmatched(candidates, new Map([[file, body]])), []);
            assert.deepStrictEqual(invocations.filter(({ opaque, program }) => opaque && program._tag === 'External' && program.name === wrapper).map(Struct.get('label')), []);
            assert.deepStrictEqual(printed, expected);
        }),
    );

    it.effect.each([
        { source: 'docker exec c rm /data', host: 'c', deletes: ['/data'] },
        { source: 'docker run --rm -w /w image rm data', host: 'image', deletes: ['/w/data'] },
        { source: 'docker compose exec web rm data', host: 'web', deletes: ['<Variable>/data'] },
        { source: 'kubectl exec pod -c c -- rm /data', host: 'pod', deletes: ['/data'] },
        { source: 'chroot /mnt rm /data', host: '/mnt', deletes: ['/data'] },
        { source: `ssh h 'cd /srv && rm "$APP" data'`, host: 'h', deletes: ['<Variable>', '/srv/data'] },
        { source: `sudo Y=/y sh -c 'rm "$Y" "$APP" data'`, deletes: ['/y', '<Variable>', '/tmp/data'] },
        { source: `sudo -E sh -c 'rm "$APP"'`, deletes: ['/app'] },
        { source: `su root -c 'rm "$APP" data'`, deletes: ['<Variable>', '/tmp/data'] },
        { source: `doas sh -c 'rm "$APP"'`, deletes: ['<Variable>'] },
    ])(
        'states that $source deletes $deletes on $host',
        Effect.fnUntraced(function* ({ source, host, deletes }) {
            const { parse } = yield* Shell;
            const cwd = '/tmp';
            const calls = yield* Effect.flatMap(parse(source, { dialect: Dialect.of('bash', { environment: { APP: '/app', PWD: cwd } }), cwd }), Struct.get('invocations'));
            assert.deepStrictEqual(
                calls.filter((call) => call.runs('rm')).map((call) => [call.host._tag === 'Remote' ? call.host.name.toString() : undefined, call.deletes.map((path) => path.toString())]),
                [[host, deletes]],
            );
        }),
    );

    it.effect.each([
        { source: 'x=1; rec "$x"; declare -n r=x; r=9; rec "$x"', args: [['1']] },
        { source: `x=1; eval "$(printf 'x=2')"; rec "$x"; rec end`, args: [['end']] },
    ])(
        'states only $args of $source, as its other calls depend on what no script says',
        Effect.fnUntraced(function* ({ source, args }) {
            const { calls, records, unmatched } = yield* analyzeBesideRun('bash', source);
            assert.deepStrictEqual(Array.getSomes(calls.map(Struct.get('args'))), args);
            assert.deepStrictEqual(Array.difference(args, records.map(Struct.get('args'))), []);
            assert.deepStrictEqual(unmatched(), []);
        }),
    );

    it.effect.each([
        { body: 'rec told', opaque: false, args: [['told']] },
        { body: 'rec told\0', opaque: true, args: [] },
    ])(
        'marks a shell opaque=$opaque over a file holding $body, as shells differ on a NUL byte',
        Effect.fnUntraced(function* ({ body, opaque, args }) {
            const file = yield* InstalledShell.use((installed) => installed.write('script', body));
            const { invocations, calls } = yield* analyzeBesideRun('bash', `/bin/sh ${file}`);
            assert.deepStrictEqual([invocations.filter((invocation) => invocation.runs('sh')).map(Struct.get('opaque')), Array.getSomes(calls.map(Struct.get('args')))], [[opaque], args]);
        }),
    );

    it.effect(
        'doubts a function once code it cannot read ran after its definition',
        Effect.fnUntraced(function* () {
            const { invocations, records } = yield* analyzeBesideRun('bash', `f() { rec old; }; f; eval "$(printf 'f() { rec new; }')"; f`);
            const programs = invocations.filter((invocation) => invocation.runs('f')).map(({ program }) => program._tag);
            assert.deepStrictEqual(records.map(Struct.get('args')), [['old'], ['new']]);
            assert.deepStrictEqual(programs, ['Function', 'Function', 'External']);
        }),
    );

    it.effect.each([
        { source: 'for a in {1..40}; do for b in {1..40}; do for c in {1..40}; do cd /w; done; done; done' },
        { source: 'x=$(date); y=$(date); while true; do x="$x$y"; y="$y$x"; cd /w; done' },
        { source: 'while true; do i=$((i+1)); cd /w; done' },
        { source: 'f() { for x; do local y=$x; cd "$y"; done; }; f $(ls) a' },
    ])(
        'reads $source within 2,048 folder lookups, and within the bound a caller sets',
        Effect.fnUntraced(function* ({ source }) {
            const [lookups, { standard }] = yield* Effect.all([Ref.make(0), InstalledDialects]);
            const counted = FileSystem.makeNoop({ stat: (path) => Effect.andThen(Ref.update(lookups, Number.increment), PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'stat', pathOrDescriptor: path })) });
            const spend = Effect.fnUntraced(function* (options: { readonly maxLoopedCommands?: number }) {
                const shell = yield* Effect.provideService(Shell.make({ processor, ...options }), FileSystem.FileSystem, counted);
                yield* Effect.flatMap(shell.parse(source, { dialect: standard.bash }), Struct.get('invocations'));
                return yield* Ref.getAndSet(lookups, 0);
            });
            assert.isAtMost(yield* spend({}), 2048);
            assert.isAtMost(yield* spend({ maxLoopedCommands: 32 }), 64);
        }),
    );

    it.effect(
        'names each call a run makes and no candidate states',
        Effect.fnUntraced(function* () {
            const { invocations, records, unmatched } = yield* analyzeBesideRun('bash', 'rec first; rec second');
            const rows = records.map(({ cwd, program, args, input }) => [cwd, program, ...args, input]);
            assert.lengthOf(rows, 2);
            assert.deepStrictEqual(unmatched([]), rows);
            assert.deepStrictEqual(unmatched(invocations.slice(1)), rows.slice(0, 1));
        }),
    );

    it.effect.prop(
        'foresees every call of any program',
        { shell: Schema.Literals(['bash', 'zsh']), source: scripts },
        Effect.fnUntraced(function* ({ shell, source }) {
            const [{ parse }, installedShell, { standard }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const program = `i=0; j=0; n=0; h() { rec h "$1" "$x"; x=h$i; return "$i"; }; ${source}`;
            const script = yield* parse(program, { dialect: standard[shell], cwd: installedShell.workspace });
            const [invocations, { records }] = yield* Effect.all([script.invocations, installedShell.run(script.argv(), {}, installedShell.workspace)]);
            assert.deepStrictEqual(installedShell.findUnmatched(records, { candidates: invocations, invocations, files: new Map() }), [], program);
        }),
        { arbitrary: { runs: 60, seed: 2026 } },
    );

    it.effect.each([
        { shell: 'bash', source: 'coproc rec worker < /dev/null; rec async & wait; rec fg' },
        { shell: 'zsh', source: 'rec worker &!\nrec async &|\nrec fg' },
    ])(
        'tells the calls $source leaves behind from the one $shell waits for',
        Effect.fnUntraced(function* ({ shell, source }) {
            const { calls } = yield* analyzeBesideRun(shell, source);
            assert.deepStrictEqual(
                calls.map((call) => [call.operand(), call.background]),
                [
                    [Option.some('worker'), true],
                    [Option.some('async'), true],
                    [Option.some('fg'), false],
                ],
            );
        }),
    );

    it.effect(
        'ends a recursive function call at one unknown recursion',
        Effect.fnUntraced(function* () {
            const { invocations, records, unmatched } = yield* analyzeBesideRun('bash', 'f() { rec step; if [ "$1" = one ]; then f two; fi; }; f one');
            assert.deepStrictEqual(records.map(Struct.get('args')), [['step'], ['step']]);
            assert.deepStrictEqual(unmatched(), []);
            assert.deepStrictEqual(
                invocations.flatMap(({ program }) => (program._tag === 'Unknown' ? [program.origin._tag] : [])),
                ['Recursion'],
            );
        }),
    );

    it.effect(
        'follows pushd into a known directory and leaves the directory after popd unknown',
        Effect.fnUntraced(function* () {
            const [installedShell, path, fs] = yield* Effect.all([InstalledShell, Path.Path, FileSystem.FileSystem]);
            const cwd = yield* fs.realPath(installedShell.workspace);
            const { calls, records } = yield* analyzeBesideRun('bash', 'pushd dir; rec inside; popd; rec outside', { cwd });
            const directory = path.join(cwd, 'dir');
            assert.deepStrictEqual(records.map(Struct.get('cwd')), [directory, cwd]);
            assert.deepStrictEqual(calls.map(Struct.get('cwd')), [Option.some(directory), Option.none()]);
        }),
    );

    it.layer(Shell.layer({ processor, programs: [{ name: 'rec', flags: '-r -o|--out=', values: { '-o': { roles: ['write'] } }, operands: [{ roles: ['delete'], count: 'rest', isRecursive: true }], abbreviates: true }] }))('with a caller row', (extended) => {
        extended.effect.each([
            { shell: 'bash', source: 'cd dir && rec -r -o out --out=o2 -- a -b < ../a.txt > log', args: ['-r', '-o', 'out', '--out=o2', '--', 'a', '-b'], deletes: ['a', '-b'], writes: ['out', 'o2', 'log'], reads: ['../a.txt'], opaque: false },
            { shell: 'zsh', source: 'f=c.txt; rec -ro"$f" --o=o2 x y', args: ['-roc.txt', '--o=o2', 'x', 'y'], deletes: ['x', 'y'], writes: ['c.txt', 'o2'], reads: [], opaque: false },
            { shell: 'bash', source: 'rec --unknown z -r w >> log', args: ['--unknown', 'z', '-r', 'w'], deletes: ['z', 'w'], writes: ['log'], reads: [], opaque: true },
        ])(
            '$shell binds $source to the paths the real program receives',
            Effect.fnUntraced(function* ({ shell, source, args, deletes, writes, reads, opaque }) {
                const path = yield* Path.Path;
                const { calls, records, unmatched } = yield* analyzeBesideRun(shell, source);
                const resolve = (names: readonly string[]) => records.flatMap(({ cwd }) => names.map((name) => path.resolve(cwd, name)));
                const texts = (fields: readonly Field[]) => fields.flatMap(({ text }) => Option.toArray(text));
                assert.deepStrictEqual(records.map(Struct.get('args')), [args]);
                assert.deepStrictEqual(unmatched(), []);
                assert.deepStrictEqual(
                    calls.map((invocation) => ({ deletes: texts(invocation.deletes), writes: texts(invocation.writes), reads: texts(invocation.reads), recursive: invocation.hasFlag('-r'), opaque: invocation.opaque })),
                    [{ deletes: resolve(deletes), writes: resolve(writes), reads: resolve(reads), recursive: true, opaque }],
                );
            }),
        );
    });
});
