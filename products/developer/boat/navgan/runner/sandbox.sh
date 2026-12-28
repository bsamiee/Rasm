set -uo pipefail
shopt -s lastpipe nullglob

# --- [VALUES] ---------------------------------------------------------------------------

repo=${1:?checkout} mode=${2:?mode}
shift 2

nonce='' pack=0 wip='' head='' object_format='' branch='' refs=keep history=full spec=''
command='' workspace='' directory='' root='' input='' ready='' desktop='' window=600
out=0 err=0 boot='' discard='' beside='' scratch='' activation=''
(($# == 0)) || declare -- "$@" || exit

project=${repo##*/}
state=${NAVGAN_RUNNER_STATE:-/home/user/.navgan}
job=${NAVGAN_RUNNER_JOBS:-/tmp/navgan-jobs-${UID}}/${nonce}
artifacts=${state}/out/${nonce}
scratch=${scratch:+${artifacts}.scratch}
index=${repo}/.git/navgan-index
boot_id=${NAVGAN_RUNNER_BOOT_ID:-$(</proc/sys/kernel/random/boot_id)} || exit
[[ -d ${state}/in && -d ${state}/out ]] || mkdir -p "${state}"/{in,out} || exit
exec 3<> <(printf '') || exit

environment='' setup=() setup_keys='' ensure=() services=()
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
    printf -v _sequence $'"${_call}" %q && ' "$@" && eval "${_sequence% && }"
}

locked() { { flock 9 && "${@:2}"; } 9>"${state}/$1.lock"; }
stamp() { { [[ -d ${1%/*} ]] || mkdir -p "${1%/*}"; } && printf '%s\n' "$2" >"$1"; }

stamped() {
    local held=''
    read -r held 2>/dev/null <"$1" && [[ ${held} == "$2" ]]
}

enter() { { [[ -d ${repo} ]] || mkdir -p "${repo}"; } && cd "${repo}" || return; }

load_spec() {
    [[ -n ${spec} ]] || return 0
    [[ -f ${state}/specs/${spec}.json ]] || exit 96
    local decoded
    decoded=$(jq -r '
    def step: . as [$digest, $record] | $record |
        @sh "[digest]=\($digest) [name]=\(.name) [run]=\(.run) [check]=\(.check // "") [limit]=\(.timeout_seconds) [keys]=\(.key_files | @sh) [checkout]=\(.key_checkout // "")";
    @sh "setup=(\(.setup | map(step))) ensure=(\(.ensure | map(step)))",
    @sh "setup_keys=\(.setup | map(.[0]) | join(" "))",
    @sh "services=(\(.services | map(@sh "[name]=\(.name) [start]=\(.start) [check]=\(.check)")))",
    ([.variables | select(length > 0) | "export -- \(map(join("=")) | @sh) || return\n"] +
     [.environment | to_entries[] | "export \(.key)=\"\(.value | gsub("\""; "\\\""))\"\n"] |
     @sh "environment=\(join(""))")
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

read_session() { read -r REPLY 2>/dev/null <"${artifacts}.pid"; }

record_session() {
    echo "$1" >"${artifacts}.pid" || {
        stop_session "$1"
        return 1
    }
}

Mode.kill() { ! read_session || stop_session "${REPLY}"; }

# --- [OWNERSHIP]

restoring() {
    local filesystem=${NAVGAN_RUNNER_HYDRATING:-}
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
    local home=${NAVGAN_RUNNER_HOME:-${HOME}}
    local roots=("${home}")
    { stamped "${state}/owned" "${boot_id}" || restoring; } && return 0
    stamp "${state}/owned" "${boot_id}" || return
    [[ ${repo}/ == "${home}"/* ]] || roots+=("${repo}")
    repair_ownership setsid -f sudo -n find "${roots[@]}" </dev/null &>/dev/null 4>&- 9>&-
}

# --- [CHECKOUT]

staged() { GIT_INDEX_FILE=${index} git "$@"; }

as_owner() { "$@" 2>/dev/null || { repair_ownership sudo -n find "${repo}" && "$@"; }; }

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
    git init -q --object-format="${object_format}" && printf '%s\n' '[core]' 'checkStat = minimal' 'trustctime = false' '[advice]' 'detachedHead = false' >>.git/config
}

needfull() {
    trailer needfull
    exit 97
}

unpack() {
    local refused
    refused=$(git index-pack --stdin --fix-thin 2>&1 >/dev/null) || {
        say "the pack was not taken in: ${refused##*$'\n'}"
        return 1
    }
}

hold_boundary() {
    [[ $2 != *' missing' ]] || shallow[${relations[$1]#* }]=''
}

previous_boundaries() {
    local relations=()
    git --no-replace-objects rev-list --format=raw --no-walk=unsorted --ignore-missing --stdin <.git/shallow |
        awk '/^commit / { boundary = $2 } /^parent / { print $2, boundary }' |
        mapfile -t relations || return
    ((${#relations[@]})) || return 0
    printf '%s\n' "${relations[@]%% *}" | git --no-replace-objects cat-file --batch-check='%(objecttype)' | mapfile -t -c 1 -C hold_boundary
}

bound_history() {
    case ${history} in
        head) ! git cat-file -e "${head}^{commit}" 2>/dev/null || grep -qxs "${head}" .git/shallow || echo "${head}" >>.git/shallow ;;
        full)
            local pending=".git/shallow.$$"
            [[ ! -s .git/shallow ]] || previous_boundaries || return
            case ${#shallow[@]} in
                0) [[ ! -f .git/shallow ]] || rm -f .git/shallow ;;
                *) { printf '%s\n' "${!shallow[@]}" | sort >"${pending}" && mv -f -- "${pending}" .git/shallow; } ||
                    {
                        rm -f -- "${pending}"; return 1
                    } ;;
            esac
            ;;
    esac
}

remove_unmirrored_ref() { [[ -n ${mirrored[$2]+x}${symbols[$2]+x} || $2 == "refs/heads/${branch}" ]] || printf 'delete %s\n' "$2"; }

set_symbolic_ref() { git symbolic-ref "$1" "${symbols[$1]}"; }

configure_remote() {
    local previous='' configured=''
    previous=$(git config --local --get checkout.remote) || [[ $? == 1 ]] || return
    [[ -z ${previous} || ${previous} == "${remote_name}" ]] || git remote remove -- "${previous}" || [[ $? == 2 ]] || return
    case ${remote_name} in
        '') [[ -z ${previous} ]] || git config --local --unset checkout.remote ;;
        *)
            configured=$(git config --local --get "remote.${remote_name}.url") || [[ $? == 1 ]] || return
            [[ ${previous} == "${remote_name}" && ${configured} == "${remote_url}" ]] || {
                git config --local "remote.${remote_name}.url" "${remote_url}" &&
                    git config --local "remote.${remote_name}.fetch" "+refs/heads/*:refs/remotes/${remote_name}/*" &&
                    git config --local checkout.remote "${remote_name}"
            }
            ;;
    esac
}

ref_requests() {
    printf 'start\nupdate refs/navgan/wip %s\nupdate refs/navgan/head %s\n' "${wip}" "${head}" || return
    [[ ${refs} == keep ]] || {
        ((${#mirrored[@]} == 0)) || printf 'update %s %s\n' "${mirrored[@]@k}" || return
        git for-each-ref --format='%(refname)' refs/heads refs/tags refs/remotes | mapfile -t -c 1 -C remove_unmirrored_ref
    } || return
    printf 'commit\n'
}

retain_added_path() { [[ ! -e $1 && ! -L $1 ]] || present+=("$1"); }

apply_snapshot() {
    local before present=()
    [[ -d .git/info ]] || mkdir -p .git/info || return
    printf '%s\n' "${ignored[@]}" >.git/info/exclude || return
    stamped "${state}/indexed/${project}" "${boot_id}" || { rm -f "${index}" && stamp "${state}/indexed/${project}" "${boot_id}"; } || return
    [[ ${refs} == keep ]] || configure_remote || return
    ref_requests | git update-ref --no-deref --stdin >/dev/null || return
    [[ ${refs} == keep ]] || each set_symbolic_ref "${!symbols[@]}" || return
    stage && before=$(staged write-tree) && as_owner staged read-tree --reset -u "${wip}" || return
    git diff --quiet "${before}" "${wip}" -- ':(glob)**/.gitignore' || case $? in
        1) as_owner staged clean -fdq || return ;;
        *) return ;;
    esac
    case ${branch} in
        '') git update-ref --no-deref HEAD "${head}" ;;
        *) git update-ref "refs/heads/${branch}" "${head}" && git symbolic-ref HEAD "refs/heads/${branch}" ;;
    esac && git reset -q && each retain_added_path "${added[@]}" || return
    ((${#present[@]} == 0)) || printf '%s\0' "${present[@]}" |
        git --literal-pathspecs add -N -f --pathspec-from-file=- --pathspec-file-nul
}

apply_checkout() {
    bound_history || return
    printf '%s\n' "${mirrored[@]}" | git rev-list --objects --quiet "${wip}" "${head}" --not --all --stdin 2>/dev/null || needfull
    apply_snapshot
}

receive() {
    local began=${EPOCHREALTIME} row remote_name='' remote_url='' installed added=() ignored=()
    local -A mirrored=() symbols=() shallow=()
    until { IFS= read -r row || return; } && [[ -z ${row} ]]; do
        case ${row} in
            'shallow '*) shallow[${row#shallow }]='' ;;
            'new '*) added+=("${row#new }") ;;
            'ignore '*) ignored+=("${row#ignore }") ;;
            'branch '*) branch=${row#branch } ;;
            'remote '*)
                row=${row#remote }
                remote_name=${row%% *} remote_url=${row#* }
                ;;
            'symref '*)
                row=${row#symref }
                symbols[${row%% *}]=${row#* }
                ;;
            *) mirrored[${row#* }]=${row%% *} ;;
        esac
    done
    enter || return
    [[ -n ${beside} ]] || locked checkout create_repository || return
    find "${state}/in" -maxdepth 1 -type f -mmin +1440 -delete || return
    case ${pack} in
        0) ;;
        @*)
            local incoming=${state}/in/${pack#@}
            (exec <"${incoming}" && rm -- "${incoming}" && unpack)
            ;;
        *) head -c "${pack}" | unpack ;;
    esac || needfull
    [[ -n ${beside} ]] || locked checkout apply_checkout || return
    [[ -z ${beside} ]] || {
        installed=$(git rev-parse -q --verify refs/navgan/wip) && [[ ${installed} == "${wip}" ]] ||
            say 'note: the sandbox is running another command, so this one reads the checkout as that command got it'
    }
    elapsed "${began}"
    apply_seconds=${REPLY}
}

Mode.sync() {
    local tree
    load_spec && receive && apply_environment || return
    ((${#setup[@]} == 0)) || locked checkout run_setup || return
    tree=$(git rev-parse "${wip}^{tree}") || return
    trailer 0 "${tree}" 0 && maintain_when_due
}

# --- [MAINTENANCE]

prune_due() {
    local pruned=${state}/pruned-${project}
    [[ -f ${pruned} ]] || touch "${pruned}" || return
    find "${pruned}" -mmin "+${NAVGAN_RUNNER_PRUNE_MINUTES:-1440}" -print -quit | read -r
}

maintain_when_due() {
    local loose packs=("${repo}"/.git/objects/pack/*.pack)
    git -C "${repo}" count-objects | read -r loose _ || return
    ((${#packs[@]} > ${NAVGAN_RUNNER_MAX_PACKS:-8} || loose > 2000)) || prune_due || return 0
    setsid -f nice -n 10 bash "$0" "${repo}" maintain </dev/null &>/dev/null 4>&- 9>&-
}

Mode.maintain() {
    local grace=${NAVGAN_RUNNER_PRUNE_GRACE:-1.hour.ago}
    exec 9>"${state}/maintain.lock" || return
    flock -n 9 || return 0
    cd "${repo}" || return
    ! prune_due || {
        git reflog expire --all --expire="${grace}" --expire-unreachable="${grace}" &&
            git -c gc.autoDetach=false -c gc.reflogExpire=never -c gc.reflogExpireUnreachable=never gc --quiet --prune="${grace}" &&
            touch "${state}/pruned-${project}" "${state}/maintained"
        return
    }
    git repack -d -q --geometric=2 && touch "${state}/maintained"
}

Mode.settle() {
    cd "${repo}" && rm -rf "${state:?}"/{in,out}/* &&
        locked maintain git repack -a -d -q && sync && echo settled
}
# --- [CREDENTIALS]

read_credentials() {
    local key value name bytes
    until { read -r key value || return; } && [[ -z ${key} ]]; do
        case ${key} in
            github-token) token=${value} ;;
            env)
                read -r name bytes <<<"${value}" && printf -v value '%b' "${bytes//??/\\x&}" || return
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
    export "GIT_AUTHOR_${1^^}=${identity[$1]}" "GIT_COMMITTER_${1^^}=${identity[$1]}" && configure_git "user.$1" "${identity[$1]}"
}

hold_token() {
    local url=https://github.com folder
    [[ -n ${token} ]] || return 0
    folder=$(mktemp -d "${NAVGAN_RUNNER_SHM:-/dev/shm}/git-XXXXXXXX") || return
    export NAVGAN_CREDENTIAL_SOCKET=${folder}/socket
    printf '%s\n' "protocol=${url%%:*}" "host=${url#*//}" username=x-access-token "password=${token}" '' |
        git credential-cache --timeout=604800 --socket "${NAVGAN_CREDENTIAL_SOCKET}" store 4>&- 9>&- || return
    token=''
    configure_git "credential.${url}.helper" '' &&
        configure_git "credential.${url}.helper" $'!f() { [ "$1" != get ] || git credential-cache --socket "$NAVGAN_CREDENTIAL_SOCKET" get; }; f' &&
        configure_git "url.${url}/.insteadOf" git@github.com: &&
        configure_git "url.${url}/.insteadOf" ssh://git@github.com/
}

release_token() {
    [[ -n ${NAVGAN_CREDENTIAL_SOCKET-} ]] || return 0
    git credential-cache --socket "${NAVGAN_CREDENTIAL_SOCKET}" exit || :
    rm -rf -- "${NAVGAN_CREDENTIAL_SOCKET%/socket}"
    unset NAVGAN_CREDENTIAL_SOCKET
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
    exec 5>"${artifacts}.serve" && flock 5 && printf '%s\n' "$1" >&5
}

port_owners() { ss -ltnpH "$@" | sed -nE 's/.*:([0-9]+) .*pid=([0-9]+).*/\1 \2/p'; }

reap_server() {
    local server session
    grep -zoP '^NAVGAN_SERVER_SESSION=\K.*' "/proc/$2/environ" 2>/dev/null | IFS= read -r -d '' server || return 0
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
    {
        each server_processes "${state}"/out/*.serve || return
        [[ -z ${ready} || ${ready} == window ]] || port_owners "sport = :${ready}" | cut -d' ' -f2
    } | mapfile -t -c 1 -C reap_server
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
    read -r ephemeral _ </proc/sys/net/ipv4/ip_local_port_range || return
    until ! kill -0 "${server_process}" 2>/dev/null; do
        members=$'\n'$(<"${cgroup}/cgroup.procs")$'\n' || return
        port_owners "sport < :${ephemeral}" | mapfile -t -c 1 -C announce_port || return
        pause 1
    done
}

# --- [STEPS]

apply_environment() {
    local -
    set +u
    eval "${environment}" && export NAVGAN=1
}

step_shell() {
    local left=$((deadline - SECONDS)) session status=0
    ((left > 0)) || return 124
    setsid timeout -s KILL "${left}" bash -c "$1" bash "${@:2}" 4>&- 9>&- &
    session=$!
    record_session "${session}" || return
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
    return 0
}

run_step() {
    local began=${SECONDS} status=0
    ran=${ran:-$1} probed=()
    ((announced++)) || event preparing
    say "${section} ${step[name]} ($1)"
    step_shell "${step[run]}" >&2 || status=$?
    ((status)) || {
        say "${section} ${step[name]} done in $((SECONDS - began))s"
        return
    }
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
    local stamped_steps=${state}/setup/${project} why='the sandbox started' held
    local steps="${boot_id} ${setup_keys}"
    ((${#setup[@]})) || return 0
    read -r held 2>/dev/null <"${stamped_steps}" || held=''
    case ${held} in
        "${steps}") return 0 ;;
        "${boot_id} "*) why='the setup steps changed' ;;
    esac
    with_steps setup setup_step "${setup[@]}" && { restoring || stamp "${stamped_steps}" "${steps}"; }
}

hash_pathspec() {
    local matched
    staged ls-files -z --format='./%(path)' -- "$1" 2>/dev/null | mapfile -d '' matched || matched=()
    sha256sum --zero -- "${matched[@]:-${1/#-/./-}}" 2>&1 || :
}

ensure_key() {
    local files=() probe=key:ensure.${step[name]}
    REPLY=${probed[${probe}]-}
    [[ -z ${REPLY} ]] || return 0
    [[ -n ${step[keys]} || -n ${step[checkout]} ]] || {
        REPLY=${step[digest]}; return
    }
    eval "files=(${step[keys]})" || return
    { printf '%s\0' "${step[digest]}" ${step[checkout]:+"${workspace}"} && each hash_pathspec "${files[@]}"; } | sha256sum | read -r REPLY
}

schedule_probe() {
    [[ -z ${step[checkout]} || -n ${workspace} ]] || return 0
    [[ -z ${step[check]} ]] || {
        checks+=("${step[check]}" "check:ensure.${step[name]}")
        ((step[limit] <= limit)) || limit=${step[limit]}
    }
    [[ -n ${step[keys]} || -n ${step[checkout]} ]] || return 0
    { ensure_key && printf '[%q]=%q ' "key:ensure.${step[name]}" "${REPLY}"; } &
}

probe_steps() {
    (($#)) || return 0
    local checks=() limit=0 batch deadline script
    batch=$(
        with_steps probe schedule_probe "$@" || return
        ((${#checks[@]} == 0)) || {
            deadline=$((SECONDS + limit))
            printf -v script '{ bash -c %q &>/dev/null; printf "[%%q]=%%s " %q "$?"; } &\n' "${checks[@]}"
            step_shell 'source /dev/fd/10' 10<<<"exec 10<&-"$'\n'"${script}wait" &
        }
        wait
    ) && eval "probed=(${batch})"
}

repair_ensure() {
    local report
    ! expired || return 124
    rm -f "${key}" && NAVGAN_ENSURE_REPAIR=${2:-0} run_step "$1" || return
    report=$([[ -z ${step[check]} ]] || step_shell "${step[check]}" 2>&1) || {
        ! expired || return 124
        [[ ${2:-0} == 1 ]] || {
            repair_ensure 'its check failed after the run' 1
            return
        }
        [[ -z ${report} ]] || printf '%s\n' "${report}" >&2
        failed=ensure.${step[name]}
        say "ensure step ${step[name]} ran, but its check still fails; the command did not run"
        return 1
    }
    ensure_key && stamp "${key}" "${REPLY}"
}

ensure_step() {
    local key=${state}/ensure/${project}/${step[name]}
    [[ -z ${step[checkout]} || -n ${workspace} ]] || return 0
    [[ ! -f ${key} ]] || {
        ensure_key || return
        stamped "${key}" "${REPLY}" || {
            repair_ensure 'its key changed'
            return
        }
        [[ -z ${step[check]} ]] || check_passes || repair_ensure 'its check failed' 1
        return
    }
    [[ -n ${step[keys]} ]] || ! check_passes || {
        ensure_key && stamp "${key}" "${REPLY}"
        return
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
    case ${section} in
        probe)
            "${visit}"
            return
            ;;
        service)
            local folder=${state}/state/${project}/services/${step[name]}
            [[ -d ${folder}/tmp ]] || install -d -m 700 "${folder}/tmp" || return
            ;;
        *) local deadline=$((SECONDS + step[limit])) ;;
    esac
    timed "${section}.${step[name]}" "${visit}"
}

with_steps() {
    local section=$1 visit=$2
    each visit_step "${@:3}"
}

prepare() {
    own_files || :
    [[ -n ${spec} ]] || return 0
    run_setup && timed checks probe_steps "${ensure[@]}" && with_steps ensure ensure_step "${ensure[@]}" || return
    [[ ${mode} == attached-run ]] || with_steps service start_service "${services[@]}" || { failed=service && return 1; }
}

Mode.setup() {
    local nonce=setup-$$ announced=1
    local artifacts=${state}/out/${nonce}
    load_spec && enter && apply_environment && locked checkout run_setup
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

Mode.service() {
    local observations=()
    load_spec && enter && apply_environment && with_steps service observe_service "${services[@]}" || return
    jq -nc '$ARGS.positional as $rows | [range(0; $rows | length; 3) as $i |
    {name: $rows[$i], ready: ($rows[$i + 1] == "true"), running: ($rows[$i + 2] == "true")}]' --args -- "${observations[@]}"
}
# --- [MEASURES]

cpu_ticks() {
    local counters IFS=' '
    read -ra counters <"${NAVGAN_RUNNER_PROC_STAT:-/proc/stat}" || return
    IFS=+
    REPLY="$((${counters[*]:1:8})) ${counters[8]}"
}

cpu_model() { awk -F': ' '/^(cpu family|model\t|cpu MHz)/ { printf "%s%d", dash, $2 + .5; dash = "-" } /^$/ { exit }' /proc/cpuinfo; }

enter_cgroup() {
    local held enter=$'
    command find "${1%/*}" -maxdepth 1 -name "navgan-*" -mmin +1 -exec rmdir {} + 2>/dev/null
    command mkdir -p "$1" && printf "%s\\n" "$2" >"$1/cgroup.procs"
  '
    held=$(</proc/self/cgroup) || return
    cgroup=${cgroup_root}${held#*::}
    cgroup=${cgroup%/*}/navgan-${nonce}-${BASHPID}
    set -- "${cgroup}" "${BASHPID}"
    eval "${enter}" 2>/dev/null || sudo -n sh -c "${enter}" sh "$@" || {
        say "cannot place the command in ${cgroup}; it did not run"
        return 1
    }
}

count_oom_kills() {
    local kills held_boot='' held=0
    grep -w oom_kill /proc/vmstat | read -r _ kills || return
    read -r held_boot held 2>/dev/null <"${state}/oom-count" || held_boot=''
    stamp "${state}/oom-count" "${boot_id} ${kills}" || return
    REPLY=-
    [[ ${held_boot} != "${boot_id}" ]] || REPLY=$((kills - held))
}

measure() {
    local total steal limit percent=- peak usage available
    read -r peak 2>/dev/null <"${cgroup}/memory.peak" || peak=-
    usage=$(awk '$1 == "usage_usec" { print $2; exit }' "${cgroup}/cpu.stat" 2>/dev/null) || usage=-
    read -r limit 2>/dev/null <"${cgroup_root}/user.slice/memory.max" || limit=-
    cpu_ticks && {
        total=$((${REPLY% *} - ${ticks% *})) steal=$((${REPLY#* } - ${ticks#* }))
        ((total <= 0)) || percent=$((100 * steal / total))
    }
    count_oom_kills || REPLY=-
    available=$(stat -f -c '%a * %S' .) && available=$((available)) || available=-
    measures=("${percent}" "${peak:--}" "${limit:--}" "${REPLY}" "${available}" "${usage:--}")
}

# --- [COMMANDS]

link_root() {
    local target
    [[ -n ${root} && ${root} != "${repo}" && (-L ${root} || ! -e ${root}) ]] || return 0
    [[ -L ${root} ]] && target=$(readlink "${root}") && [[ ${target} == "${repo}" ]] && return 0
    { mkdir -p "${root%/*}" && ln -sfnT "${repo}" "${root}"; } 2>/dev/null ||
        { sudo -n mkdir -p "${root%/*}" && sudo -n ln -sfnT "${repo}" "${root}"; }
}

watch_client() {
    local size
    [[ -z ${input} ]] || until ! read -r size || ((size == 0)); do
        head -c "${size}" || break
    done 2>/dev/null
    exec >/dev/null || return
    cat
    until read_session; do
        kill -0 $$ 2>/dev/null || return 0
        pause .05
    done
    : >"${artifacts}.cancelled"
    stop_session "${REPLY}"
}

stop_watchers() {
    [[ -z ${client} || -e ${artifacts}.cancelled ]] || {
        watchers+=("${client}")
        pgrep -P "${client}" | mapfile -t -O "${#watchers[@]}" watchers || case $? in
            1) ;;
            *) say 'could not list the client watcher children' ;;
        esac
    }
    ((${#watchers[@]} == 0)) || {
        kill -KILL "${watchers[@]}"
        wait "${watchers[@]}"
    } 2>/dev/null || :
    [[ -z ${client} || ! -e ${artifacts}.cancelled ]] || { wait "${client}"; } 2>/dev/null || :
}

record_changes() {
    local revisions=() written patch=${artifacts}.patch
    git rev-parse refs/navgan/wip{,'^{tree}'} | mapfile -t revisions || return
    [[ ${revisions[0]} == "${wip}" ]] || say 'note: the checkout was re-synced while this command ran; its result may mix old and new files'
    stage && written=$(staged write-tree) || return
    [[ -e ${artifacts}.cancelled || ${written} == "${revisions[1]}" ]] ||
        { git diff --binary --full-index "${revisions[0]}" "${written}" >"${patch}" && bytes=$(stat -c %s "${patch}"); } || return
    tree=${written}
}

remove_scratch() {
    [[ -z ${scratch} ]] || rm -rf -- "${state}/in/${nonce}.scratch" "${scratch}"
}

conclude() {
    local tree=- bytes=0
    cd "${repo}" || exit
    release_token
    [[ -n ${beside}${scratch} ]] || locked checkout record_changes || say "could not record the command's file changes"
    rm -f "${artifacts}".{pid,serve,cancelled,hand-back}
    trailer "$1" "${tree}" "${bytes}" "${measures[@]}"
    ((${#measures[@]} == 0)) || maintain_when_due || :
    exit "$1"
}

execute() {
    local status=0 began client='' watchers=() session hand_back=/dev/null handed='' ticks measures=() cgroup processor open_files
    local cgroup_root=${NAVGAN_RUNNER_CGROUP_ROOT:-/sys/fs/cgroup}
    set +m
    trap 'release_token; remove_scratch' EXIT
    cd "${repo}" || return
    link_root || :
    each configure_identity "${!identity[@]}" && apply_environment || return
    case ${desktop} in
        ?*) join_desktop && ready=${ready:-window} || return ;;
    esac
    hold_token || return
    began=${EPOCHREALTIME}
    [[ -n ${beside} ]] || locked checkout prepare || status=$?
    elapsed "${began}"
    processor=$(cpu_model) || processor=''
    event "timing ${blocked_seconds} ${apply_seconds} ${REPLY} ${processor}" || return
    ((status == 0)) || {
        event "failed-step ${failed}"
        conclude "${status}"
    }
    cd -- "${repo}/${directory}" 2>/dev/null || {
        say "the sandbox's checkout has no directory ${directory}; the command did not run"
        event no-directory
        conclude 125
    }
    [[ -z ${scratch} ]] || {
        mv -T -- "${state}/in/${nonce}.scratch" "${scratch}" || conclude 125
        export NAVGAN_CHECKOUT=${repo}
        printf -v command '%sbash -c %q' "${activation:+${activation} }" "cd -- ${scratch@Q} || exit 125"$'\n'"${command}" || conclude 125
    }

    open_files=$(ulimit -Hn) && ulimit -n "${open_files}" || return
    [[ -z ${root} ]] || {
        hand_back=${artifacts}.hand-back
        : >"${hand_back}" && export NAVGAN_HAND_BACK=${hand_back} || return
    }
    rm -f "${artifacts}.pid" || return
    [[ ${mode} != serve ]] || export NAVGAN_SERVER_SESSION=${nonce} || return
    cpu_ticks || return
    ticks=${REPLY}
    enter_cgroup && exec 7</dev/null && event started || return
    [[ ${mode} == run ]] || {
        exec 8<&0 || return
        coproc { watch_client <&8; }
        client=$!
        [[ -z ${input} ]] || exec 7<&"${COPROC[0]}"- || return
    }
    setsid env "${passed[@]}" bash -c "${command}" <&7 4>&- 7<&- 8<&- &
    session=$!
    exec 7<&- 8<&-
    record_session "${session}" || {
        stop_watchers
        return 1
    }
    case ${mode}:${root} in
        serve:*)
            mark_server "${session}" || {
                stop_session "${session}"
                stop_watchers
                return 1
            }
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
    [[ -e ${artifacts}.cancelled ]] || {
        read -r handed <"${hand_back}" || :
        [[ -z ${handed} ]] || event "hand-back ${handed}"
    }
    event "exited ${status}"
    stop_watchers
    measure
    conclude "${status}"
}

Mode.attached-run() { load_spec && read_credentials && receive && event synced && execute; }

Mode.serve() {
    reap_servers || say 'could not list all previous servers'
    Mode.attached-run
}

Mode.fetch-patch() {
    [[ -n ${discard} ]] || cat "${artifacts}.patch" || return
    rm -f "${artifacts}.patch"
}

# --- [DETACHED]

renew() { echo "${EPOCHSECONDS}" >"${job}/lease"; }

supervise() {
    local runner renewed
    trap remove_scratch EXIT
    echo "${BASHPID}" >"${job}/pid" || return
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
    mv "${job}"/{pid,done}
}

follow() {
    local live=(${1:+--follow --sleep-interval=.05 "--pid=$1"}) streams=() key status=0
    event attached && exec 8<&0 || return
    tail "${live[@]}" -c "+$((out + 1))" "${job}/out" &
    streams+=("$!")
    tail "${live[@]}" -c "+$((err + 1))" "${job}/err" >&2 &
    streams+=("$!")
    {
        until ! read -r -N 1 key; do
            case ${key} in
                H) renew || break ;;
                C) : >"${job}/cancel" || break ;;
            esac
        done
        kill "${streams[@]}"
    } <&8 2>/dev/null &
    { wait "${streams[0]}" && wait "${streams[1]}"; } 2>/dev/null || {
        status=255
        kill "${streams[@]}" 2>/dev/null || :
    }
    kill -KILL $! 2>/dev/null || :
    exit "${status}"
}

Mode.run() {
    load_spec && read_credentials && receive || return
    [[ -d ${job%/*} ]] || install -d -m 700 "${job%/*}" || return
    find "${job%/*}" -mindepth 1 -maxdepth 1 -mmin +60 ! -exec test -e '{}/pid' ';' -exec rm -rf {} + || return
    mkdir -m 700 "${job}" && touch "${job}"/{out,err} && stamp "${job}/boot" "${boot_id}" && renew && event "boot ${boot_id}" || return
    ! read -r -t 0 || { read -r && [[ ${REPLY} != C ]]; } || {
        rm -rf "${job}"
        exit 98
    }
    event armed || return
    supervise </dev/null >>"${job}/out" 2>>"${job}/err" &
    exec 4>&- && follow "$!"
}

Mode.reattach() {
    local supervisor=''
    [[ -d ${job} || ${boot} != "${boot_id}" ]] || exit 97
    stamped "${job}/boot" "${boot_id}" || exit 98
    read -r supervisor 2>/dev/null <"${job}/pid" || [[ -f ${job}/done ]] || exit 255
    follow "${supervisor}"
}

Mode.cancel-run() { [[ ! -d ${job} ]] || : >"${job}/cancel"; }

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

join_run() { [[ -n ${beside} ]] && git -C "${repo}" rev-parse -q --verify HEAD &>/dev/null && event beside; }

case ${mode} in
    run | attached-run | sync | serve)
        exec 4>"${state}/run.lock" || exit
        began=${EPOCHREALTIME}
        flock -n 4 && beside='' || join_run || { beside='' && say 'waiting for a previous run on the sandbox' && flock 4; } || exit
        elapsed "${began}"
        blocked_seconds=${REPLY}
        [[ ${mode} == run && -z ${beside} ]] || exec 4>&- || exit
        ;;
esac

declare -F "Mode.${mode}" >/dev/null || {
    say "unknown runner mode ${mode}"
    exit 2
}
"Mode.${mode}"
