set -euo pipefail
shopt -s inherit_errexit nullglob

# --- [VALUES] ---------------------------------------------------------------------------

mode=${1:?mode} repo=${BOATPARTY_RUNNER_REPO:-/home/user/${2:?project}}
shift 2

nonce='' pack=0 wip='' head='' branch='' refs=keep history=full spec=''
command='' workspace='' directory='' root='' input='' ready='' desktop='' window=600
out=0 err=0 boot='' discard='' beside=''
(($# == 0)) || declare -- "$@"

project=${repo##*/}
unset BOATPARTY_RUNNER_REPO
state=${BOATPARTY_RUNNER_STATE:-/home/user/.boatparty}
job=${BOATPARTY_RUNNER_JOBS:-/tmp/boatparty-jobs-${UID}}/${nonce}
index=${repo}/.git/boatparty-index
boot_id=${BOATPARTY_RUNNER_BOOT_ID:-$(</proc/sys/kernel/random/boot_id)}
[[ -d ${state}/in && -d ${state}/out ]] || mkdir -p "${state}"/{in,out}
exec 3<> <(:)

environment='' setup=() ensure=() services=()
apply_seconds=0 blocked_seconds=0
announced=0 failed='' ran='' token='' passed=()
declare -A identity=() probed=()

# --- [OPERATIONS] -----------------------------------------------------------------------
say() { printf 'navgan: %s\n' "$*" >&2; }
event() { printf '\n%s!%s\n' "${nonce}" "$*" >&2; }
trailer() { printf '\n%s %s\n' "${nonce}" "$*" >&2; }

# --- [STATE]

pause() { read -r -t "$1" -u 3 || :; }

elapsed() {
    local -i past=$((${EPOCHREALTIME/[!0-9]/} - ${1/[!0-9]/}))
    printf -v REPLY '%d.%03d' $((past / 1000000)) $((past / 1000 % 1000))
}

each() {
    local _call=$1 _sequence
    shift
    (($#)) || return 0
    printf -v _sequence $'"${_call}" %q && ' "$@"
    eval "${_sequence% && }"
}

locked() { { flock 9 && "${@:2}"; } 9>"${state}/$1.lock"; }
stamp() {
    { [[ -d ${1%/*} ]] || mkdir -p "${1%/*}"; } && printf '%s\n' "$2" >"$1"
}

stamped() {
    local held=''
    { read -r held <"$1"; } 2>/dev/null
    [[ ${held} == "$2" ]]
}

enter() { { [[ -d ${repo} ]] || mkdir -p "${repo}"; } && cd "${repo}"; }

load_spec() {
    [[ -n ${spec} ]] || return 0
    [[ -f ${state}/specs/${spec}.json ]] || exit 96
    local decoded
    decoded=$(jq -r '
    def step: @sh "[name]=\(.name) [run]=\(.run) [check]=\(.check // "") [limit]=\(.timeout_seconds // 600) [keys]=\(.key_files // [] | join("\n")) [checkout]=\(.key_checkout // "")";
    @sh "setup=(\(.setup | map(step))) ensure=(\(.ensure | map(step)))",
    @sh "services=(\(.services | map(@sh "[name]=\(.name) [start]=\(.start) [check]=\(.check)")))",
    @sh "environment=\(.environment | map("export \(.[0])=\"\(.[1] | gsub("\""; "\\\""))\"\n") | add // "")"
  ' "${state}/specs/${spec}.json") && eval "${decoded}"
}

# --- [SESSIONS]

stop_session() {
    local signal=TERM attempts=10
    until ((attempts-- == 0)); do
        pkill "-${signal}" -s "$1" && signal=0 ||
            { [[ ${signal} != 0 ]] && kill -TERM "$1" 2>/dev/null; } || return 0
        pause .5
    done
    pkill -KILL -s "$1" || kill -KILL "$1" 2>/dev/null || :
}

read_session() { { read -r REPLY <"${state}/out/${nonce}.pid"; } 2>/dev/null; }

Mode.kill() { ! read_session || stop_session "${REPLY}"; }

# --- [OWNERSHIP]

restoring() {
    local filesystem=${BOATPARTY_RUNNER_HYDRATING:-}
    case ${filesystem} in
        '') filesystem=$(findmnt -no FSTYPE -T "${repo}") || return ;;
    esac
    [[ ${filesystem} == @(1|fuse*) ]]
}

repair_ownership() {
    local group
    group=$(id -g) && "$@" -xdev ! -user "${UID}" -exec chown -h "${UID}:${group}" {} +
}

own_files() {
    local home=${BOATPARTY_RUNNER_HOME:-${HOME}}
    local roots=("${home}")
    { stamped "${state}/owned" "${boot_id}" || restoring; } && return 0
    stamp "${state}/owned" "${boot_id}"
    [[ ${repo}/ == "${home}"/* ]] || roots+=("${repo}")
    repair_ownership setsid -f sudo -n find "${roots[@]}" </dev/null &>/dev/null 4>&- 9>&-
}

# --- [CHECKOUT]

staged() { GIT_INDEX_FILE=${index} git "$@"; }

as_owner() {
    "$@" 2>/dev/null || { repair_ownership sudo -n find "${repo}" && "$@"; }
}

stage() {
    local attempts=5
    until ((attempts-- == 0)); do
        staged add -A 2>/dev/null && return
        pause .2
    done
    as_owner staged add -A
}

create_repository() {
    [[ ! -d .git ]] || return 0
    git init -q
    printf '%s\n' '[core]' 'checkStat = minimal' 'trustctime = false' '[advice]' 'detachedHead = false' >>.git/config
}

needfull() {
    trailer needfull
    exit 97
}

unpack() {
    local refused
    refused=$(git index-pack --stdin --fix-thin 2>&1 >/dev/null) || {
        say "the pack was not taken in: ${refused##*$'\n'}"; return 1
    }
}

unpack_file() {
    local descriptor status=0
    exec {descriptor}<"$1" || return
    rm "$1" && unpack <&"${descriptor}" || status=$?
    exec {descriptor}<&-
    return "${status}"
}

hold_boundary() {
    local parents objects
    parents=$(git cat-file commit "$2" 2>/dev/null | sed -n '1,/^$/s/^parent //p') || return 0
    [[ -n ${parents} ]] || return 0
    objects=$(git cat-file --batch-check <<<"${parents}") || return 0
    [[ ${objects} != *' missing'* ]] || kept+=("$2")
}

bound_history() {
    local kept=()
    case ${history} in
        head) ! git cat-file -e "${head}^{commit}" 2>/dev/null || grep -qxs "${head}" .git/shallow || echo "${head}" >>.git/shallow ;;
        full)
            [[ -f .git/shallow ]] || return 0
            mapfile -t -c 1 -C hold_boundary <.git/shallow
            ((${#kept[@]})) || {
                rm .git/shallow; return
            }
            printf '%s\n' "${kept[@]}" >.git/shallow
            ;;
    esac
}

remove_unmirrored_ref() {
    [[ -z ${2} || -n ${mirrored[$2]+x} || $2 == "refs/heads/${branch}" ]] || printf 'delete %s\n' "$2"
}

update_mirrored_ref() { printf 'update %s %s\n' "$1" "${mirrored[$1]}"; }

mirror_refs() {
    local current
    current=$(git for-each-ref --format='%(refname)' refs/heads refs/tags refs/remotes) || return
    {
        each update_mirrored_ref "${!mirrored[@]}" &&
            mapfile -t -c 1 -C remove_unmirrored_ref <<<"${current}"
    } | git update-ref --no-deref --stdin
}

retain_added_path() { [[ ! -e $1 && ! -L $1 ]] || present+=("$1"); }

apply_snapshot() {
    local before present=()
    [[ -d .git/info ]] || mkdir -p .git/info
    printf '%s\n' "${ignored[@]}" >.git/info/exclude
    stamped "${state}/indexed/${project}" "${boot_id}" || { rm -f "${index}" && stamp "${state}/indexed/${project}" "${boot_id}"; }
    [[ ${refs} == keep ]] || mirror_refs
    printf 'update refs/boatparty/%s %s\n' wip "${wip}" head "${head}" | git update-ref --stdin
    stage
    before=$(staged write-tree)
    as_owner staged read-tree --reset -u "${wip}"
    git diff --quiet "${before}" "${wip}" -- ':(glob)**/.gitignore' || as_owner staged clean -fdq
    case ${branch} in
        '') git update-ref --no-deref HEAD "${head}" ;;
        *) git update-ref "refs/heads/${branch}" "${head}" && git symbolic-ref HEAD "refs/heads/${branch}" ;;
    esac
    git reset -q
    each retain_added_path "${added[@]}"
    ((${#present[@]} == 0)) || printf '%s\0' "${present[@]}" |
        git --literal-pathspecs add -N -f --pathspec-from-file=- --pathspec-file-nul
}

apply_checkout() {
    bound_history
    git rev-list --objects --quiet "${wip}" "${head}" "${mirrored[@]}" --not --all 2>/dev/null || needfull
    apply_snapshot
}

receive() {
    local began=${EPOCHREALTIME} row remote='' origin installed added=() ignored=()
    local -A mirrored=()
    until ! IFS= read -r row || [[ -z ${row} ]]; do
        case ${row} in
            'new '*) added+=("${row#new }") ;;
            'ignore '*) ignored+=("${row#ignore }") ;;
            'remote '*) remote=${row#remote } ;;
            *) mirrored[${row#* }]=${row%% *} ;;
        esac
    done
    enter
    [[ -n ${beside} ]] || locked checkout create_repository
    [[ -n ${beside} || -z ${remote} ]] || {
        origin=$(git config --get remote.origin.url) || [[ $? == 1 ]] || return
        [[ ${origin} == "${remote}" ]] || {
            git config remote.origin.url "${remote}" &&
                git config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
        } || return
    }
    find "${state}/in" -type f -mmin +1440 -delete
    case ${pack} in
        0) ;;
        @*) unpack_file "${state}/in/${pack#@}" ;;
        *) head -c "${pack}" | unpack ;;
    esac || needfull
    [[ -n ${beside} ]] || locked checkout apply_checkout
    [[ -z ${beside} ]] || {
        installed=$(git rev-parse -q --verify refs/boatparty/wip) && [[ ${installed} == "${wip}" ]] ||
            say 'note: the sandbox is running another command, so this one reads the checkout as that command got it'
    }
    elapsed "${began}"
    apply_seconds=${REPLY}
}

Mode.sync() {
    local tree
    load_spec
    receive
    apply_environment
    locked checkout run_setup
    tree=$(git rev-parse "${wip}^{tree}") || return
    trailer 0 "${tree}" 0
    maintain_when_due
}

# --- [MAINTENANCE]

prune_due() {
    local pruned=${state}/pruned-${project} due
    [[ -f ${pruned} ]] || touch "${pruned}"
    due=$(find "${pruned}" -mmin "+${BOATPARTY_RUNNER_PRUNE_MINUTES:-1440}") && [[ -n ${due} ]]
}

maintain_when_due() {
    local counted loose packs=("${repo}"/.git/objects/pack/*.pack)
    counted=$(git -C "${repo}" count-objects) && read -r loose _ <<<"${counted}" || return
    ((${#packs[@]} > ${BOATPARTY_RUNNER_MAX_PACKS:-8} || loose > 2000)) || prune_due || return 0
    BOATPARTY_RUNNER_REPO=${repo} setsid -f nice -n 10 bash "$0" maintain "${project}" </dev/null &>/dev/null 4>&- 9>&-
}

Mode.maintain() {
    local grace=${BOATPARTY_RUNNER_PRUNE_GRACE:-1.hour.ago}
    exec 9>"${state}/maintain.lock"
    flock -n 9 || return 0
    cd "${repo}" || return
    ! prune_due || {
        git reflog expire --all --expire="${grace}" --expire-unreachable="${grace}"
        git -c gc.autoDetach=false -c gc.reflogExpire=never -c gc.reflogExpireUnreachable=never gc --quiet --prune="${grace}"
        touch "${state}/pruned-${project}" "${state}/maintained"
        return
    }
    git repack -d -q --geometric=2
    touch "${state}/maintained"
}

Mode.settle() {
    load_spec
    cd "${repo}" || return
    rm -rf "${state:?}"/{in,out}/*
    locked maintain git repack -a -d -q
    sync
    echo settled
}
# --- [CREDENTIALS]

read_credentials() {
    local key value name bytes
    until ! read -r key value || [[ -z ${key} ]]; do
        case ${key} in
            github-token) token=${value} ;;
            env)
                read -r name bytes <<<"${value}"
                printf -v value '%b' "${bytes//??/\\x&}"
                passed+=("${name}=${value}")
                ;;
            *) identity[${key#git-}]=${value} ;;
        esac
    done
}

configure_git() {
    local entry=${GIT_CONFIG_COUNT:-0}
    export "GIT_CONFIG_KEY_${entry}=$1" "GIT_CONFIG_VALUE_${entry}=$2" GIT_CONFIG_COUNT=$((entry + 1))
}

configure_identity() {
    export "GIT_AUTHOR_${1^^}=${identity[$1]}" "GIT_COMMITTER_${1^^}=${identity[$1]}"
    configure_git "user.$1" "${identity[$1]}"
}

hold_token() {
    local url=https://github.com
    [[ -n ${token} ]] || return 0
    BOATPARTY_CREDENTIAL_SOCKET=$(mktemp -d "${BOATPARTY_RUNNER_SHM:-/dev/shm}/git-XXXXXXXX")/socket
    export BOATPARTY_CREDENTIAL_SOCKET
    printf '%s\n' "protocol=${url%%:*}" "host=${url#*//}" username=x-access-token "password=${token}" '' |
        git credential-cache --timeout=604800 --socket "${BOATPARTY_CREDENTIAL_SOCKET}" store 4>&- 9>&-
    token=''
    configure_git "credential.${url}.helper" ''
    configure_git "credential.${url}.helper" $'!f() { [ "$1" != get ] || git credential-cache --socket "$BOATPARTY_CREDENTIAL_SOCKET" get; }; f'
    configure_git "url.${url}/.insteadOf" git@github.com:
    configure_git "url.${url}/.insteadOf" ssh://git@github.com/
}

release_token() {
    [[ -n ${BOATPARTY_CREDENTIAL_SOCKET-} ]] || return 0
    git credential-cache --socket "${BOATPARTY_CREDENTIAL_SOCKET}" exit || :
    rm -rf -- "${BOATPARTY_CREDENTIAL_SOCKET%/socket}"
    unset BOATPARTY_CREDENTIAL_SOCKET
}
# --- [DESKTOP]

desktop_variable() {
    case $2 in
        DISPLAY=* | XAUTHORITY=* | DBUS_SESSION_BUS_ADDRESS=* | XDG_RUNTIME_DIR=* | XDG_SESSION_TYPE=* | XDG_CURRENT_DESKTOP=*) declare -gx "$2" ;;
    esac
}

join_desktop() {
    local limit=$((SECONDS + 60)) session
    until session=$(pgrep -u "${UID}" -n -x 'openbox|xfce4-session|gnome-session.*|startplasma.*') && [[ -n ${DISPLAY-} ]]; do
        ((SECONDS < limit)) || { say 'timed out waiting for a desktop session' && return 1; }
        [[ -z ${session} ]] || mapfile -t -d '' -c 1 -C desktop_variable 2>/dev/null <"/proc/${session}/environ" || :
        [[ -n ${DISPLAY-} ]] || pause 1
    done
}

match_window_owner() {
    [[ -z ${found} ]] || return 0
    local owner
    owner=$(xdotool getwindowpid "$2" 2>/dev/null) || return 0
    [[ ${members} != *$'\n'"${owner}"$'\n'* ]] || found=1
}

window_open() {
    local found='' members windows
    members=$(pgrep -s "$1") && windows=$(xdotool search --onlyvisible --name '' 2>/dev/null) || return
    members=$'\n'${members}$'\n'
    mapfile -t -c 1 -C match_window_owner <<<"${windows}"
    [[ -n ${found} ]]
}

# --- [SERVERS]

mark_server() {
    exec 5>"${state}/out/${nonce}.serve" && flock 5 && printf '%s\n' "$1" >&5
}

port_owners() { ss -ltnpH "$@" | sed -nE 's/.*:([0-9]+) .*pid=([0-9]+).*/\1 \2/p'; }

reap_server() {
    local server session
    IFS= read -r -d '' server < <(grep -zoP '^BOATPARTY_SERVER_SESSION=\K.*' "/proc/$2/environ" 2>/dev/null) || return 0
    flock -n "${state}/out/${server}.serve" rm -f "${state}/out/${server}.serve" || return 0
    session=$(ps -o sid= -p "$2") || return 0
    stop_session "${session// /}"
    say "stopped orphaned server session ${session// /}"
}

server_processes() {
    local leader
    leader=$(<"$1") && pgrep -s "${leader}" && return
    rm -f "$1"
}

reap_servers() {
    mapfile -t -c 1 -C reap_server < <(
        each server_processes "${state}"/out/*.serve
        [[ -z ${ready} ]] || port_owners "sport = :${ready}" | cut -d' ' -f2
    )
}

announce_ready() {
    local listeners
    until case ${ready} in
        window) window_open "$1" ;;
        *) listeners=$(ss -ltnH "sport = :${ready}") && [[ -n ${listeners} ]] ;;
    esac; do
        kill -0 "$1" 2>/dev/null || return 0
        pause .5
    done
    event ready
}

announce_port() {
    local port=${2% *} process=${2#* }
    [[ ${seen} != *" ${port} "* && ${members} == *$'\n'"${process}"$'\n'* ]] || return 0
    case ${seen} in
        ' ')
            mark_server "${server_process}" || return
            [[ ! -d ${job} ]] || : >"${job}/listening" || return
            ;;
    esac
    seen+="${port} "
    event "listening ${port}"
}

announce_ports() {
    local server_process=$1 members ephemeral seen=' '
    read -r ephemeral _ </proc/sys/net/ipv4/ip_local_port_range
    until ! kill -0 "${server_process}" 2>/dev/null; do
        members=$'\n'$(<"${cgroup}/cgroup.procs")$'\n'
        mapfile -t -c 1 -C announce_port < <(port_owners "sport < :${ephemeral}")
        pause 1
    done
}

# --- [STEPS]

apply_environment() {
    local -
    set +u
    eval "${environment}"
    export BOATPARTY=1
}

step_shell() {
    local left=$((deadline - SECONDS)) session status=0
    ((left > 0)) || return 124
    setsid timeout -s KILL "${left}" bash -c "$1" bash "${@:2}" 4>&- 9>&- &
    session=$!
    echo "${session}" >"${state}/out/${nonce}.pid"
    { wait "${session}"; } 2>/dev/null || status=$?
    ((status == 0 || SECONDS < deadline)) || pkill -KILL -s "${session}" || :
    return "${status}"
}

check_passes() {
    [[ -n ${step[check]} ]] || return
    local key=check:${section}.${step[name]}
    case ${probed[${key}]-unread} in
        0) ;;
        unread) step_shell "${step[check]}" &>/dev/null ;;
        *) return 1 ;;
    esac
}

expired() {
    ((SECONDS >= deadline)) || return 1
    failed=${section}.${step[name]}
    say "${failed} timed out after ${step[limit]}s"
}

run_step() {
    local began=${SECONDS} status=0
    ran=${ran:-$1} probed=()
    ((announced++)) || event preparing
    say "${section} ${step[name]} ($1)"
    step_shell "${step[run]}" >&2 || status=$?
    ((status)) || { say "${section} ${step[name]} done in $((SECONDS - began))s" && return; }
    ! expired || return 124
    failed=${section}.${step[name]}
    say "${section} step ${step[name]} failed (exit ${status}); the command did not run"
    return "${status}"
}

setup_step() {
    check_passes && return
    ! expired || return 124
    run_step "${why}"
}

run_setup() {
    local stamped_steps=${state}/setup/${project} why='the sandbox started' steps
    ((${#setup[@]})) || return 0
    steps=$(sha256sum <<<"${setup[*]}") || return
    steps="${boot_id} ${steps}"
    ! stamped "${stamped_steps}" "${steps}" || return 0
    [[ ! -f ${stamped_steps} || $(<"${stamped_steps}") != "${boot_id} "* ]] || why='the setup steps changed'
    with_steps setup execute_step "${setup[@]}" && { restoring || stamp "${stamped_steps}" "${steps}"; }
}

hash_pathspec() {
    local matched
    mapfile -d '' matched < <(staged ls-files -z -- "$1" 2>/dev/null)
    sha256sum -- "${matched[@]:-$1}" 2>&1 || :
}

hash_key() {
    local files
    mapfile -t files <<<"${step[keys]}"
    { printf '%s\n' "${step[run]}" ${step[checkout]:+"${workspace}"} && each hash_pathspec "${files[@]}"; } | sha256sum
}

with_ensure_key() {
    local probe=key:ensure.${step[name]}
    local digest=${probed[${probe}]-}
    case ${digest} in
        '') digest=$(hash_key) || return ;;
    esac
    "$@" "${digest}"
}

schedule_probe() {
    checks+=("${step[name]}" "${step[check]}")
    limit=$((step[limit] > limit ? step[limit] : limit))
}

background_probe_key() {
    {
        local digest
        digest=$(hash_key) && printf '[%q]=%q ' "key:ensure.${step[name]}" "${digest}"
    } &
}

probe_steps() {
    (($#)) || return 0
    local checks=() limit=0 batch keys checked=''
    with_steps ensure schedule_probe "$@"
    local deadline=$((SECONDS + limit))
    exec {batch}< <(step_shell $'
        until (($# == 0)); do
            [[ ! $2 ]] || {
                bash -c "$2" &>/dev/null
                printf "[%q]=%q " "check:ensure.$1" "$?"
            } &
            shift 2
        done
        wait
    ' "${checks[@]}")
    keys=$(with_steps ensure background_probe_key "$@" && wait)
    IFS= read -r -d '' checked <&"${batch}" || :
    exec {batch}<&-
    eval "probed=(${keys} ${checked})"
}

ensure_attempt() {
    BOATPARTY_ENSURE_REPAIR=$1 run_step "$2" || return
    status=0
    case ${step[check]} in
        ?*) report=$(step_shell "${step[check]}" 2>&1) || {
            status=$?
            ! expired || return 124
        } ;;
    esac
}

repair_ensure() {
    local repair=${2:-0} status=0 report=''
    ! expired || return 124
    rm -f "${key}" || return
    ensure_attempt "${repair}" "$1" || return
    ((status == 0 || repair == 1)) || ensure_attempt 1 'its check failed after the run' || return
    ((status)) || {
        with_ensure_key stamp "${key}"; return
    }
    [[ -z ${report} ]] || printf '%s\n' "${report}" >&2
    say "ensure step ${step[name]} ran, but its check still fails; the command did not run"
    failed=ensure.${step[name]}
    return 1
}

ensure_step() {
    local key=${state}/ensure/${project}/${step[name]}
    [[ -z ${step[checkout]} || -n ${workspace} ]] || return 0
    [[ ! -f ${key} ]] || {
        with_ensure_key stamped "${key}" || {
            repair_ensure 'its key changed'; return
        }
        [[ -z ${step[check]} ]] || check_passes || repair_ensure 'its check failed' 1
        return
    }
    [[ -n ${step[keys]} ]] || ! check_passes || {
        with_ensure_key stamp "${key}"; return
    }
    repair_ensure 'first run'
}

timed() {
    local began=${EPOCHREALTIME} status=0
    ran=''
    "${@:2}" || status=$?
    elapsed "${began}"
    [[ -z ${ran} && ${REPLY} == 0.0* ]] || event "step $1 ${REPLY} ${ran}"
    return "${status}"
}

visit_step() {
    local -A step="($1)"
    "${visit}"
}

with_steps() {
    local section=$1 visit=$2
    each visit_step "${@:3}"
}

execute_step() {
    local deadline=$((SECONDS + step[limit]))
    timed "${section}.${step[name]}" "${section}_step"
}

prepare() {
    own_files || :
    run_setup && timed checks probe_steps "${ensure[@]}" && with_steps ensure execute_step "${ensure[@]}" || return
    local service_action=start_service
    [[ ${mode} == attached-run ]] || with_steps service service_step "${services[@]}" || { failed=service && return 1; }
}

Mode.setup() {
    nonce=setup-$$ announced=1
    load_spec
    enter
    apply_environment
    locked checkout run_setup
}

# --- [SERVICES]

service_ready() { TMPDIR=${folder}/tmp timeout 10 bash -c "${step[check]}" </dev/null &>/dev/null 9>&-; }

start_service() {
    local limit=$((SECONDS + 120))
    service_ready && return
    TMPDIR=${folder}/tmp setsid -f flock -n "${folder}/running" bash -c "${step[start]}" </dev/null &>>"${folder}/output.log" 4>&- 9>&- || return
    until service_ready; do
        ((SECONDS < limit)) || { say "${step[name]} failed readiness; see ${folder}/output.log" && return 1; }
        pause .5
    done
}

observe_service() {
    local ready=true running=true
    service_ready || { ready=false && flock -n "${folder}/running" true && running=false; } || :
    observations+=("${step[name]}" "${ready}" "${running}")
}

service_step() {
    local folder=${state}/state/${project}/services/${step[name]}
    { [[ -d ${folder}/tmp ]] || install -d -m 700 "${folder}/tmp"; } &&
        timed "${section}.${step[name]}" "${service_action}"
}

Mode.service() {
    local observations=() service_action=observe_service
    load_spec
    enter
    apply_environment
    with_steps service service_step "${services[@]}"
    jq -nc '$ARGS.positional as $rows | [range(0; $rows | length; 3) as $i |
    {name: $rows[$i], ready: ($rows[$i + 1] == "true"), running: ($rows[$i + 2] == "true")}]' --args -- "${observations[@]}"
}
# --- [MEASURES]

cpu_ticks() {
    local counters IFS=' '
    read -ra counters <"${BOATPARTY_RUNNER_PROC_STAT:-/proc/stat}"
    IFS=+
    REPLY="$((${counters[*]:1:8})) ${counters[8]}"
}

cpu_model() { awk -F': ' '/^(cpu family|model\t|cpu MHz)/ { printf "%s%d", dash, $2 + .5; dash = "-" } /^$/ { exit }' /proc/cpuinfo; }

enter_cgroup() {
    local held enter=$'
    find "${1%/*}" -maxdepth 1 -name "boatparty-*" -mmin +1 -exec rmdir {} + 2>/dev/null
    mkdir -p "$1" && echo "$2" >"$1/cgroup.procs"
  '
    held=$(</proc/self/cgroup)
    cgroup=${cgroup_root}${held#*::}
    cgroup=${cgroup%/*}/boatparty-${nonce}-${BASHPID}
    set -- "${cgroup}" "${BASHPID}"
    sh -c "${enter}" sh "$@" 2>/dev/null || sudo -n sh -c "${enter}" sh "$@" || {
        say "cannot place the command in ${cgroup}; it did not run"
        return 1
    }
}

count_oom_kills() {
    local row kills held_boot='' held=0
    row=$(grep -w oom_kill /proc/vmstat) && read -r _ kills <<<"${row}" || return
    { read -r held_boot held <"${state}/oom-count"; } 2>/dev/null || :
    stamp "${state}/oom-count" "${boot_id} ${kills}" || return
    REPLY=-
    [[ ${held_boot} != "${boot_id}" ]] || REPLY=$((kills - held))
}

measure() {
    local total steal limit percent=- peak usage available
    { read -r peak <"${cgroup}/memory.peak"; } 2>/dev/null || :
    usage=$(awk '$1 == "usage_usec" { print $2; exit }' "${cgroup}/cpu.stat" 2>/dev/null) || usage=-
    { read -r limit <"${cgroup_root}/user.slice/memory.max"; } 2>/dev/null || :
    cpu_ticks
    total=$((${REPLY% *} - ${ticks% *})) steal=$((${REPLY#* } - ${ticks#* }))
    ((total <= 0)) || percent=$((100 * steal / total))
    count_oom_kills || REPLY=-
    available=$(stat -f -c '%a * %S' .) && available=$((available)) || available=-
    measures=("${percent}" "${peak:--}" "${limit:--}" "${REPLY}" "${available}" "${usage:--}")
}

# --- [COMMANDS]

link_root() {
    local target
    [[ -n ${root} && ${root} != "${repo}" && (-L ${root} || ! -e ${root}) ]] || return 0
    target=$(readlink "${root}") && [[ ${target} == "${repo}" ]] && return 0
    { mkdir -p "${root%/*}" && ln -sfn "${repo}" "${root}"; } 2>/dev/null ||
        { sudo -n mkdir -p "${root%/*}" && sudo -n ln -sfn "${repo}" "${root}"; }
}

watch_client() {
    local size
    [[ -z ${input} ]] || until ! read -r size || ((size == 0)); do
        head -c "${size}" || break
    done 2>/dev/null
    exec >/dev/null
    cat
    until read_session; do
        kill -0 $$ 2>/dev/null || return 0
        pause .05
    done
    : >"${state}/out/${nonce}.cancelled"
    stop_session "${REPLY}"
}

record_changes() {
    local base revisions patch=${state}/out/${nonce}.patch
    revisions=$(git rev-parse refs/boatparty/wip{,'^{tree}'}) || return
    base=${revisions%%$'\n'*}
    [[ ${base} == "${wip}" ]] || say 'note: the checkout was re-synced while this command ran; its result may mix old and new files'
    stage && tree=$(staged write-tree) || return
    [[ -e ${state}/out/${nonce}.cancelled || ${tree} == "${revisions#*$'\n'}" ]] && return
    git diff --binary --full-index "${base}" "${tree}" >"${patch}" && bytes=$(stat -c %s "${patch}")
}

conclude() {
    local tree=- bytes=0
    cd "${repo}" || return
    release_token
    [[ -n ${beside} ]] || locked checkout record_changes || say "could not record the command's file changes"
    rm -f "${state}/out/${nonce}".{pid,serve,cancelled,hand-back}
    trailer "$1" "${tree}" "${bytes}" "${measures[@]}"
    ((${#measures[@]} == 0)) || maintain_when_due || :
    exit "$1"
}

execute() {
    local status=0 began client='' watchers=() session hand_back=/dev/null handed='' source=/dev/null ticks measures=() cgroup processor open_files
    local cgroup_root=${BOATPARTY_RUNNER_CGROUP_ROOT:-/sys/fs/cgroup}
    set +m
    trap release_token EXIT
    cd "${repo}" || return
    link_root || :
    each configure_identity "${!identity[@]}"
    apply_environment
    case ${desktop} in
        ?*) join_desktop && ready=${ready:-window} || return ;;
    esac
    hold_token
    began=${EPOCHREALTIME}
    [[ -n ${beside} ]] || locked checkout prepare || status=$?
    elapsed "${began}"
    processor=$(cpu_model) || processor=''
    event "timing ${blocked_seconds} ${apply_seconds} ${REPLY} ${processor}"
    ((status == 0)) || { event "failed-step ${failed}" && conclude "${status}"; }
    cd -- "${repo}/${directory}" 2>/dev/null || {
        say "the sandbox's checkout has no directory ${directory}; the command did not run"
        event no-directory
        conclude 125
    }

    open_files=$(ulimit -Hn) && ulimit -n "${open_files}"
    [[ -z ${root} ]] || {
        hand_back=${state}/out/${nonce}.hand-back
        : >"${hand_back}"
        export BOATPARTY_HAND_BACK=${hand_back}
    }
    rm -f "${state}/out/${nonce}.pid"
    [[ ${mode} != serve ]] || export BOATPARTY_SERVER_SESSION=${nonce}
    cpu_ticks
    ticks=${REPLY}
    enter_cgroup
    exec 8<&0
    event started
    [[ ${mode} == run ]] || {
        exec 7< <(watch_client <&8)
        client=$!
        source=${input:+/dev/fd/7}
        source=${source:-/dev/null}
    }
    setsid env "${passed[@]}" bash -c "${command}" <"${source}" 4>&- 7<&- 8<&- &
    session=$!
    exec 7<&- 8<&-
    echo "${session}" >"${state}/out/${nonce}.pid"
    case ${mode}:${root} in
        serve:*)
            mark_server "${session}"
            [[ -z ${ready} ]] || {
                announce_ready "${session}" </dev/null >/dev/null &
                watchers=("$!")
            }
            ;;
        *:?*)
            announce_ports "${session}" </dev/null >/dev/null &
            watchers=("$!")
            ;;
    esac

    { wait "${session}"; } 2>/dev/null || status=$?
    [[ -e ${state}/out/${nonce}.cancelled ]] || {
        read -r handed <"${hand_back}" || :
        [[ -z ${handed} ]] || event "hand-back ${handed}"
        [[ -z ${client} ]] || mapfile -t -O 1 watchers < <(echo "${client}" && pgrep -P "${client}")
    }
    event "exited ${status}"
    ((${#watchers[@]} == 0)) || {
        kill -KILL "${watchers[@]}"
        wait "${watchers[@]}"
    } 2>/dev/null || :
    [[ -z ${client} ]] || { wait "${client}"; } 2>/dev/null || :
    measure
    conclude "${status}"
}

Mode.attached-run() {
    load_spec
    read_credentials
    receive
    event synced
    execute
}

Mode.serve() {
    reap_servers
    Mode.attached-run
}

Mode.fetch-patch() {
    [[ -n ${discard} ]] || cat "${state}/out/${nonce}.patch"
    rm -f "${state}/out/${nonce}.patch"
}

# --- [DETACHED]

renew() { echo "${EPOCHSECONDS}" >"${job}/lease"; }

supervise() {
    local runner renewed
    echo "${BASHPID}" >"${job}/pid"
    set -m
    execute 4>&- &
    runner=$!
    set +m
    until ! kill -0 "${runner}" 2>/dev/null; do
        [[ ! -e ${job}/listening ]] || exec 4>&-
        read -r renewed <"${job}/lease" || renewed=${EPOCHSECONDS}
        [[ ! -e ${job}/cancel && $((EPOCHSECONDS - renewed)) -lt ${window} ]] || {
            kill -TERM -- "-${runner}" || break
            Mode.kill || :
            kill -KILL -- "-${runner}" 2>/dev/null || :
            trailer 143 - 0
            break
        }
        pause .05
    done
    { wait "${runner}"; } 2>/dev/null || :
    rm "${job}/pid"
}

follow() {
    local live=(${1:+--follow --sleep-interval=.05 "--pid=$1"}) streams=() key status=0
    event attached
    tail "${live[@]}" -c "+$((out + 1))" "${job}/out" &
    streams+=("$!")
    tail "${live[@]}" -c "+$((err + 1))" "${job}/err" >&2 &
    streams+=("$!")
    exec 8<&0
    {
        until ! read -r -N 1 key; do
            case ${key} in
                H) renew ;;
                C) : >"${job}/cancel" ;;
            esac
        done
        kill "${streams[@]}"
    } <&8 2>/dev/null &
    { wait "${streams[0]}" && wait "${streams[1]}"; } 2>/dev/null || status=255
    kill -KILL $! 2>/dev/null || :
    exit "${status}"
}

Mode.run() {
    load_spec
    read_credentials
    receive
    [[ -d ${job%/*} ]] || install -d -m 700 "${job%/*}"
    find "${job%/*}" -mindepth 1 -maxdepth 1 -mmin +60 ! -exec test -e '{}/pid' ';' -exec rm -rf {} +
    mkdir -m 700 "${job}"
    touch "${job}"/{out,err}
    stamp "${job}/boot" "${boot_id}"
    renew
    event "boot ${boot_id}"
    ! read -r -t 0 || { read -r && [[ ${REPLY} != C ]] || { rm -rf "${job}" && exit 98; }; }
    event armed
    supervise </dev/null >>"${job}/out" 2>>"${job}/err" &
    exec 4>&-
    follow "$!"
}

Mode.reattach() {
    local supervisor=''
    [[ -d ${job} || ${boot} != "${boot_id}" ]] || exit 97
    stamped "${job}/boot" "${boot_id}" || exit 98
    read -r supervisor 2>/dev/null <"${job}/pid" || :
    follow "${supervisor}"
}

Mode.cancel-run() { [[ ! -d ${job} ]] || : >"${job}/cancel"; }

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

join_run() { [[ -n ${beside} ]] && git -C "${repo}" rev-parse -q --verify HEAD &>/dev/null && event beside; }

case ${mode} in
    run | attached-run | sync | serve)
        exec 4>"${state}/run.lock"
        began=${EPOCHREALTIME}
        flock -n 4 && beside='' || join_run || { beside='' && say 'waiting for a previous run on the sandbox' && flock 4; }
        elapsed "${began}"
        blocked_seconds=${REPLY}
        [[ ${mode} == run && -z ${beside} ]] || exec 4>&-
        ;;
esac

declare -F "Mode.${mode}" >/dev/null || { say "unknown runner mode ${mode}" && exit 2; }
"Mode.${mode}"
