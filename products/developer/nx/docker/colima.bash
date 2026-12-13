#!/usr/bin/env bash
set -eu

((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 1))) || {
    printf 'Colima leases require Bash 4.1 or newer\n' >&2
    exit 69
}

# --- [PROFILE] --------------------------------------------------------------------------

action=${1:?expected serve, upgrade, clean or reset}
case ${action} in
    serve | upgrade | clean | reset) shift ;;
    *)
        printf 'Unknown Colima action: %s\n' "${action}" >&2; exit 64
        ;;
esac
home=${COLIMA_HOME:?COLIMA_HOME must name the workspace Colima directory}
profile_arg=--profile=${COLIMA_PROFILE:-default}
case ${profile_arg#*=} in
    colima | default) profile=default ;;
    *) profile=${COLIMA_PROFILE#colima-} ;;
esac
case ${profile} in
    '' | . | .. | */*)
        printf 'Invalid Colima profile: %s\n' "${profile}" >&2; exit 64
        ;;
esac

state="${home}/_nx/${profile}"
host="unix://${home}/${profile}/docker.sock"
command -v flock >/dev/null || {
    printf 'Colima leases require flock on PATH\n' >&2; exit 69
}
waiter='tail'
if [[ ${action} == serve ]] && ! tail --version &>/dev/null; then
    waiter=$(command -v gtail) || {
        printf 'Colima leases require GNU coreutils tail or gtail on PATH\n' >&2; exit 69
    }
fi
mkdir -p -- "${state}"

# --- [COMMANDS] -------------------------------------------------------------------------

readonly -a vm=(env -u LIMA_HOME -u DOCKER_HOST -u DOCKER_CONTEXT COLIMA_HOME="${home}" DOCKER_CONFIG="${state}/docker" colima)
readonly -a engine=(env -u DOCKER_CONTEXT docker --host "${host}")

# --- [REAPER] ---------------------------------------------------------------------------

reap() {
    local gate lease
    trap 'exec {watch}>&-' EXIT
    exec {gate}>>"${state}/gate.lock" {lease}>>"${state}/lease.lock"
    while :; do
        flock "${state}/lease.lock" true
        flock "${gate}"
        flock --nonblock -E 75 "${lease}" && break
        case $? in 75) flock --unlock "${gate}" ;; *) return "$?" ;; esac
    done

    [[ -e ${state}/started ]] || return 0
    local label=org.testcontainers labels leftovers
    local -a filters=(--filter "label=${label}=true") ids
    {
        labels=$("${engine[@]}" container ls --format "{{eq (.Label \"${label}\") \"true\"}}")
        if [[ ${labels} != *false* ]]; then
            leftovers=$("${engine[@]}" container ls --all --quiet "${filters[@]}")
            [[ -z ${leftovers} ]] || {
                mapfile -t ids <<<"${leftovers}"
                "${engine[@]}" container rm --force --volumes "${ids[@]}"
            }
            "${engine[@]}" network prune --force "${filters[@]}"
            "${engine[@]}" volume prune --all --force "${filters[@]}"
            "${vm[@]}" stop "${profile_arg}"
        fi
    } {gate}>&- {lease}>&- {watch}>&-
    rm -- "${state}/started"
}

# --- [COMPOSITION] ----------------------------------------------------------------------

exec {gate}>>"${state}/gate.lock" {lease}>>"${state}/lease.lock"
flock "${gate}"
case ${action} in
    upgrade | reset)
        flock --nonblock -E 75 "${lease}" || case $? in
            75)
                printf 'Colima profile %s has active Nx leases\n' "${profile}" >&2; exit 75
                ;;
            *) exit "$?" ;;
        esac
        ;;
    *) flock --shared "${lease}" ;;
esac

if [[ ${action} == reset ]]; then
    {
        "${vm[@]}" delete --data --force "${profile_arg}"
        rm -f -- "${state}/started"
        if [[ -n ${COLIMA_CACHE_HOME-} ]]; then
            "${vm[@]}" prune --force
        fi
    } {gate}>&- {lease}>&-
    exit
fi

exec {watch}>>"${state}/reaper.lock"
if flock --nonblock -E 75 "${watch}"; then
    (
        set -m
        exec {gate}>&- {lease}>&-
        reap </dev/null >"${state}/reaper.log" 2>&1 &
    )
else
    case $? in 75) : ;; *) exit "$?" ;; esac
fi
exec {watch}>&-

{
    if ! "${vm[@]}" status "${profile_arg}" &>/dev/null; then
        : >"${state}/started"
        cpus=$(getconf _NPROCESSORS_ONLN)
        "${vm[@]}" start --mount none --port-forwarder grpc --cpus "$((cpus / 2 + (cpus < 2)))" "$@" \
            --activate=false --ssh-config=false --foreground=false --runtime=docker "${profile_arg}"
    fi
    "${engine[@]}" version --format '{{.Server.Version}}' >/dev/null
} {gate}>&- {lease}>&-
exec {gate}>&-
case ${action} in
    serve)
        owners=${NX_INVOCATION_ANCESTOR_PIDS:-${PPID}}
        printf 'Docker Engine ready at %s\n' "${host}"
        exec "${waiter}" --follow --pid="${owners##*,}" /dev/null
        ;;
    upgrade) "${vm[@]}" update "${profile_arg}" {lease}>&- ;;
    clean)
        {
            "${engine[@]}" image prune --all --force
            "${engine[@]}" builder prune --force
        } {lease}>&-
        ;;
esac
