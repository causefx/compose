#!/bin/bash
VERSION=v2.7.0
### ChangeNotes: Listings print as boxed tables with a footer line and the next command; up all and images --pull show one row per service or image; a mistyped action suggests the nearest name; nextport prints only the number when piped.
set -o pipefail
GITHUB="https://github.com/causefx/compose"
GITHUB_RAW_BASE="https://raw.githubusercontent.com/causefx/compose/main"
GITHUB_RAWURL="$GITHUB_RAW_BASE/compose.sh"
SCRIPT_ARGS=( "$@" )
SCRIPT_PATH="$(readlink -f "$0")"
SCRIPT_WORKING_DIR="$(dirname "$SCRIPT_PATH")"

LATEST_RELEASE=""
LATEST_CHANGES=""
EXTRA_ARGS=()
DockerCmd=()
declare -A PROJECT_STATUS=()
PROJECT_STATUS_LOADED=0
declare -a CTR_SVC=() CTR_NAME=() CTR_STATUS=() CTR_PORTS=()
# Env file values live in ENV_VAL, not shell variables, so a key like VERSION
# cannot overwrite script state. SHELL_ENV is the exported environment at start,
# the fallback for ${VAR} expansion.
declare -A ENV_VAL=() SHELL_ENV=()
while IFS= read -r _env_name; do
    SHELL_ENV["$_env_name"]="${!_env_name}"
done < <(compgen -e)
unset _env_name

### Colors:
c_red="\033[0;31m"
c_green="\033[0;32m"
c_yellow="\033[0;33m"
c_blue="\033[0;34m"
c_teal="\033[0;36m"
c_dim="\033[2m"
c_bold="\033[1m"
c_reset="\033[0m"

Banner() {
    local title=" ${*^^} "
    local fill=$(( 44 - ${#title} ))
    local bar
    if (( fill < 8 )); then
        fill=8
    fi
    printf -v bar '%*s' "$fill" ''
    bar="${bar// /━}"
    printf "\n%b%s%s%b\n" "${c_bold}${c_teal}" "$title" "$bar" "$c_reset"
}

Say() {
    local kind="$1"
    shift
    local color="$c_teal" mark="·" stream=1
    case "$kind" in
        ok) color="$c_green"; mark="✔" ;;
        warn) color="$c_yellow"; mark="!" ;;
        bad) color="$c_red"; mark="✘" ;;
        baderr) color="$c_red"; mark="✘"; stream=2 ;;
        info) color="$c_teal"; mark="·" ;;
        next)
            # A command to run next: the same arrow and color as under a table.
            printf "  %b→%b  %b%s%b\n" "$c_dim" "$c_reset" "$c_teal" "$*" "$c_reset"
            return 0
            ;;
    esac
    # Many failures print ✘ and return 0; a scheduled run's ■ line counts them.
    [[ "$kind" == bad* ]] && RUN_ERRORS=$((${RUN_ERRORS:-0} + 1))
    printf "  %b%s%b  %s\n" "$color" "$mark" "$c_reset" "$*" >&"$stream"
}

NonInteractive() {
    # Scheduled jobs set this. Do not key off stdout: Ask runs inside $(), so
    # stdout is a pipe even on a normal terminal.
    [[ "${COMPOSE_NONINTERACTIVE:-0}" == 1 ]] && return 0
    if { : </dev/tty >/dev/tty; } 2>/dev/null; then
        return 1
    fi
    [[ -t 0 ]] && return 1
    return 0
}

Ask() {
    local reply
    if [[ "${COMPOSE_NONINTERACTIVE:-0}" == 1 ]]; then
        printf '%s' ""
        return 0
    fi
    printf "  %b?%b  %s " "$c_teal" "$c_reset" "$1" >&2
    if { : </dev/tty >/dev/tty; } 2>/dev/null; then
        IFS= read -r reply </dev/tty || reply=""
    elif [[ -t 0 ]]; then
        IFS= read -r reply || reply=""
    else
        reply=""
    fi
    printf '%s' "$reply"
}

ColumnWidth() {
    local max="$1"
    shift
    local item
    for item in "$@"; do
        if (( ${#item} > max )); then
            max=${#item}
        fi
    done
    printf '%s' "$max"
}

### Boxed tables
# Table cells and panel lines are printed with %s, so text from env files, logs,
# and image names is never read as a printf escape. These are the colors above
# as real escape bytes, for use inside a cell.
printf -v e_red '%b' "$c_red"
printf -v e_green '%b' "$c_green"
printf -v e_yellow '%b' "$c_yellow"
printf -v e_teal '%b' "$c_teal"
printf -v e_dim '%b' "$c_dim"
printf -v e_bold '%b' "$c_bold"
printf -v e_reset '%b' "$c_reset"

# Sets VIS_LEN to the columns $1 takes on screen: color codes take none, and a
# multi-byte character takes one in any locale (cron often runs with LANG unset).
VisLen() {
    local s="$1"
    while [[ "$s" == *$'\e['*m* ]]; do
        s="${s%%$'\e['*}${s#*$'\e['*m}"
    done
    local LC_ALL=C
    s="${s//[$'\x80'-$'\xbf']/}"
    VIS_LEN=${#s}
}

# Sets VIS_CUT to $1 cut to $2 columns, ending in … when text was dropped.
VisCut() {
    local s="$1" max="$2" out="" n=0 i=0 ch len rest code
    VisLen "$s"
    if (( VIS_LEN <= max )); then
        VIS_CUT="$s"
        return 0
    fi
    (( max < 2 )) && max=2
    local LC_ALL=C
    len=${#s}
    while (( i < len )); do
        ch="${s:i:1}"
        if [[ "$ch" == $'\e' ]]; then
            rest="${s:i}"
            code="${rest%%m*}m"
            out+="$code"
            i=$((i + ${#code}))
            continue
        fi
        if [[ "$ch" != [$'\x80'-$'\xbf'] ]]; then
            (( n >= max - 1 )) && break
            n=$((n + 1))
        fi
        out+="$ch"
        i=$((i + 1))
    done
    VIS_CUT="${out}…${e_reset}"
}

# Sets TERM_COLS to the width tables may use, or 0 for no limit. Output that is
# not a terminal (a pipe, a schedule log) is never cut. COMPOSE_COLUMNS overrides.
TermWidth() {
    local cols="${COMPOSE_COLUMNS:-}"
    TERM_COLS=0
    if [[ "$cols" =~ ^[0-9]+$ ]]; then
        TERM_COLS="$cols"
        return 0
    fi
    [[ -t 1 ]] || return 0
    cols="${COLUMNS:-}"
    [[ "$cols" =~ ^[0-9]+$ ]] || cols="$(tput cols 2>/dev/null || true)"
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
    # Leave the last column free: some terminals wrap a line that fills it.
    (( cols > 20 )) && cols=$((cols - 1))
    TERM_COLS="$cols"
}

# Sets FILL to $2 repeated $1 times.
Fill() {
    FILL=""
    (( $1 > 0 )) || return 0
    printf -v FILL '%*s' "$1" ''
    FILL="${FILL// /$2}"
}

# A boxed grid. Cells may carry e_* colors; put the row mark in the first cell.
#   TableNew <aligns> <header>...   one l or r per column
#   TableRow <cell>...
#   TableRule                       a line between groups of rows
#   TableEnd                        prints it, shrinking the widest column to fit
TableNew() {
    TBL_ALIGN="$1"
    shift
    TBL_N=${#TBL_ALIGN}
    TBL_HEAD=("$@")
    TBL_CELLS=()
    TBL_KIND=()
}

TableRow() {
    local i
    for ((i = 1; i <= TBL_N; i++)); do
        TBL_CELLS+=("${!i:-}")
    done
    TBL_KIND+=(row)
}

TableRule() {
    [[ ${#TBL_KIND[@]} -gt 0 && "${TBL_KIND[-1]}" != rule ]] && TBL_KIND+=(rule)
    return 0
}

# TableLine <left> <middle> <right>: one horizontal border, using TBL_W.
TableLine() {
    local i line="$1"
    for ((i = 0; i < TBL_N; i++)); do
        Fill $((TBL_W[i] + 2)) "─"
        line+="$FILL"
        (( i < TBL_N - 1 )) && line+="$2"
    done
    printf '  %s%s%s\n' "$e_dim" "${line}$3" "$e_reset"
}

# TableCells <bold 0|1> <cell>...: one row of cells between borders.
TableCells() {
    local bold="$1" i cell line=""
    shift
    for ((i = 0; i < TBL_N; i++)); do
        cell="${1:-}"
        shift || true
        VisCut "$cell" "${TBL_W[i]}"
        cell="$VIS_CUT"
        VisLen "$cell"
        Fill $((TBL_W[i] - VIS_LEN)) " "
        [[ "$bold" -eq 1 ]] && cell="${e_bold}${cell}${e_reset}"
        if [[ "${TBL_ALIGN:i:1}" == r ]]; then
            cell="${FILL}${cell}"
        else
            cell="${cell}${FILL}"
        fi
        line+="${e_dim}│${e_reset} ${cell} "
    done
    printf '  %s%s│%s\n' "$line" "$e_dim" "$e_reset"
}

TableEnd() {
    local i k total widest
    TBL_W=()
    for ((i = 0; i < TBL_N; i++)); do
        VisLen "${TBL_HEAD[i]:-}"
        TBL_W[i]=$VIS_LEN
    done
    for ((k = 0; k < ${#TBL_CELLS[@]}; k++)); do
        VisLen "${TBL_CELLS[k]}"
        i=$((k % TBL_N))
        (( VIS_LEN > TBL_W[i] )) && TBL_W[i]=$VIS_LEN
    done
    TermWidth
    if (( TERM_COLS > 0 )); then
        total=$((3 + 3 * TBL_N))
        for ((i = 0; i < TBL_N; i++)); do
            total=$((total + TBL_W[i]))
        done
        while (( total > TERM_COLS )); do
            widest=0
            for ((i = 1; i < TBL_N; i++)); do
                (( TBL_W[i] > TBL_W[widest] )) && widest=$i
            done
            (( TBL_W[widest] <= 8 )) && break
            TBL_W[widest]=$((TBL_W[widest] - 1))
            total=$((total - 1))
        done
    fi
    TableLine "╭" "┬" "╮"
    TableCells 1 "${TBL_HEAD[@]}"
    TableLine "├" "┼" "┤"
    k=0
    for i in "${TBL_KIND[@]}"; do
        if [[ "$i" == rule ]]; then
            TableLine "├" "┼" "┤"
            continue
        fi
        TableCells 0 "${TBL_CELLS[@]:k:TBL_N}"
        k=$((k + TBL_N))
    done
    TableLine "╰" "┴" "╯"
}

# The same grid printed one row at a time while work runs, so the widths are
# given up front and a long cell is cut to its column.
#   TableLiveOpen <aligns> <width>... -- <header>...
#   TableLiveRow <cell>...
#   TableLiveClose
TableLiveOpen() {
    TBL_ALIGN="$1"
    shift
    TBL_N=${#TBL_ALIGN}
    TBL_W=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do
        TBL_W+=("$1")
        shift
    done
    shift
    TBL_LIVE=1
    TableLine "╭" "┬" "╮"
    TableCells 1 "$@"
    TableLine "├" "┼" "┤"
}

TableLiveRow() {
    TableCells 0 "$@"
}

TableLiveClose() {
    [[ "${TBL_LIVE:-0}" -eq 1 ]] || return 0
    TBL_LIVE=0
    TableLine "╰" "┴" "╯"
}

# Panel <color> <title> <line>...: a box with its title in the top border, for
# text that is not a table (log lines, an error, a group of help entries).
# PANEL_MIN sets a least inner width so stacked panels line up.
Panel() {
    local color="$1" title="$2" line width
    shift 2
    VisLen "$title"
    width=$((VIS_LEN + 2))
    (( ${PANEL_MIN:-0} > width )) && width=$PANEL_MIN
    for line in "$@"; do
        VisLen "$line"
        (( VIS_LEN > width )) && width=$VIS_LEN
    done
    TermWidth
    if (( TERM_COLS > 0 && width + 6 > TERM_COLS )); then
        width=$((TERM_COLS - 6))
        (( width < 20 )) && width=20
    fi
    VisCut "$title" $((width - 2))
    title="$VIS_CUT"
    VisLen "$title"
    Fill $((width - VIS_LEN - 1)) "─"
    printf '  %s╭─%s %s %s%s╮%s\n' "$color" "$e_reset" "$title" "$color" "$FILL" "$e_reset"
    for line in "$@"; do
        VisCut "$line" "$width"
        line="$VIS_CUT"
        VisLen "$line"
        Fill $((width - VIS_LEN)) " "
        printf '  %s│%s %s%s %s│%s\n' "$color" "$e_reset" "$line" "$FILL" "$color" "$e_reset"
    done
    Fill $((width + 2)) "─"
    printf '  %s╰%s╯%s\n' "$color" "$FILL" "$e_reset"
}

# Foot <text>: a line under a table, flush with its left border.
Foot() {
    printf '  %s%s\n' "$*" "$e_reset"
}

# Sets NEXT_TEXT to "→ command", for the end of a Foot line or a line of its own.
NextCmd() {
    NEXT_TEXT="${e_dim}→${e_reset} ${e_teal}$*${e_reset}"
}

# Add an action here. Help, dispatch, scheduling, and dc.bash read this list.
# name|flags|function|function args|options|description
# flags: s = next dc word is the service name
#        j = can be scheduled (dc schedule add)
#        d = probe for docker compose before running
#        h = hidden from help, completion, and schedule add
# options: words the action accepts after its name or service; drive help,
#          dc tab completion, and which options a schedule may pass.
ActionSpec() {
    cat <<'EOF'
# @actions
# @group Run
up|sjd|RunCompose|up -d||Create and start containers
down|sd|RunCompose|down||Stop and remove containers, networks
start|sd|RunCompose|start||Start service(s)
stop|sd|RunCompose|stop||Stop service(s)
restart|sd|RunCompose|restart||Restart service container(s)
build|sd|RunCompose|build||Build service image(s)
pause|sd|RunCompose|pause||Pause service(s)
unpause|sd|RunCompose|unpause||Unpause service(s)
exec|sd|Exec|||Run a command in a service
cp|sd|Cp|||Copy files to or from a service
# @group Check
list|sjd|List|||List services and env files
ps|sjd|Ps|||Show container(s)
issue|sjd|Issue|||Show containers that need attention
logs|sd|Logs|||Show service logs
top|sd|RunCompose|top||Show processes in a container
stats|sd|Stats|||Show CPU, memory, and network
images|sjd|ShowImages|list|--pull|List compose images; --pull pulls updates
config|sd|RunCompose|config||Render compose file(s)
cmd|sd|Cmd|||Print docker compose up with env files
ports|sj|CheckPorts|||Show ports from all env files
nextport|j|NextPort|||Show the next free host port
df|j|Disk|||Show Docker disk usage
clean|j|Clean||--yes|Remove unused images, cache, containers, networks, and volumes
# @group Services
enable|sd|Toggle|enable||Enable service(s), or one app: enable <service> <app>
disable|sd|Toggle|disable||Disable service(s), or one app: disable <service> <app>
archive|sd|Archive|||Archive service(s); refuses up, can disable when down
unarchive|sd|Unarchive|||Restore archived service(s)
create|s|Create|||Create service
import|s|Import|||Turn a pasted docker run command or compose file into a service
add|sd|Add|||Add an app to a service compose file
remove|sd|Remove|||Remove service
rename|sd|Rename|||Rename a service folder and env keys
move|sd|Move|||Move a service to another host
receive|s|Receive|||Receive a service from another host
edit|s|EditFile|||Edit service
env|s|EditEnv|||Edit project or service env file
envs|s|Envs||values fill extract|List, fill, or extract env vars for a service
where||Where|||Show where an env var is used
unused||Unused|||List unused env vars and ask to remove
tidy|j|TidyEnv||--undo|Organize the env file; --undo restores the backup
# @group Script
update|j|UpdateScript||--check --force|Check for and install a newer version
host|j|Host||add list|Add a host for move, or list saved hosts
setup||Setup||bashrc|Add the dc.bash source line to ~/.bashrc
schedule||Schedule||list add remove logs|Manage scheduled compose actions
docs||Docs|||Show command documentation
help||Help|||This help menu
path|h|Path|||Print script and APPS paths
version|h|UpdateScript|--check||Display version
pull|hsd|ShowImages|pull||Old name for images --pull
hosts|h|Hosts|||Old name for host list
prune|h|Clean|||Old name for clean
# @end
EOF
}

EachAction() {
    local line
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        printf '%s\n' "$line"
    done < <(ActionSpec)
}

# Sets ACT_FLAGS, ACT_FN, ACT_ARGS, ACT_OPTS, ACT_DESC for action $1. Exit 1 if unknown.
ActionLookup() {
    local name flags fn args opts desc
    ACT_FLAGS="" ACT_FN="" ACT_ARGS="" ACT_OPTS="" ACT_DESC=""
    while IFS='|' read -r name flags fn args opts desc; do
        [[ "$name" == "$1" ]] || continue
        ACT_FLAGS="$flags" ACT_FN="$fn" ACT_ARGS="$args" ACT_OPTS="$opts" ACT_DESC="$desc"
        return 0
    done < <(EachAction)
    return 1
}

# ActionHasFlag <action> <flag>
ActionHasFlag() {
    ActionLookup "$1" || return 1
    [[ "$ACT_FLAGS" == *"$2"* ]]
}

# ActionHasOption <action> <word>: word is in the action's options column.
ActionHasOption() {
    ActionLookup "$1" || return 1
    [[ -n "$2" && " $ACT_OPTS " == *" $2 "* ]]
}

# Prints the names of visible actions whose flags contain $1, space separated.
ActionsWithFlag() {
    local name flags out=""
    while IFS='|' read -r name flags _; do
        [[ "$flags" == *h* ]] && continue
        [[ "$flags" == *"$1"* ]] && out+="$name "
    done < <(EachAction)
    printf '%s' "${out% }"
}

Help() {
    local line name flags fn args opts desc entry i
    local -a titles=() bodies=() lines=()
    local width=0

    printf "\n"
    Foot "${e_bold}dc${e_reset} <action> [service] [args]"
    Foot "${e_dim}compose.sh -a <action> [-s service] [-e env file] [-- args]${e_reset}"
    printf "\n"
    Foot "${e_dim}dc logs plex --tail 100${e_reset}"
    Foot "${e_dim}dc move plex root@other-host${e_reset}"
    Foot "${e_dim}dc host add root@other-host${e_reset}"
    Foot "${e_dim}dc schedule add images --pull 0 4 '*' '*' '*'${e_reset}"
    Foot "${e_dim}dc docs images${e_reset}"
    printf "\n"
    # One panel per group, all as wide as the longest entry.
    while IFS= read -r line; do
        if [[ "$line" == "# @group "* ]]; then
            line="${line#\# @group }"
            titles+=("${line^}")
            bodies+=("")
            continue
        fi
        [[ -z "$line" || "$line" == \#* || ${#titles[@]} -eq 0 ]] && continue
        IFS='|' read -r name flags fn args opts desc <<< "$line"
        [[ "$flags" == *h* ]] && continue
        printf -v entry '%s%-10s%s  %s' "$e_teal" "$name" "$e_reset" "$desc"
        [[ -n "$opts" ]] && entry+="  ${e_dim}[${opts// /|}]${e_reset}"
        VisLen "$entry"
        (( VIS_LEN > width )) && width=$VIS_LEN
        bodies[-1]+="${entry}"$'\n'
    done < <(ActionSpec)
    PANEL_MIN="$width"
    for i in "${!titles[@]}"; do
        lines=()
        while IFS= read -r line; do
            [[ -n "$line" ]] && lines+=("$line")
        done <<< "${bodies[$i]}"
        [[ ${#lines[@]} -gt 0 ]] || continue
        Panel "$e_dim" "${e_bold}${titles[$i]}${e_reset}" "${lines[@]}"
    done
    PANEL_MIN=0
}

# Sets EDIT_DIST to the number of single-letter edits between $1 and $2.
EditDistance() {
    local a="$1" b="$2" i j cost
    local -a prev=() cur=()
    for ((j = 0; j <= ${#b}; j++)); do
        prev[j]=$j
    done
    for ((i = 1; i <= ${#a}; i++)); do
        cur=("$i")
        for ((j = 1; j <= ${#b}; j++)); do
            cost=1
            [[ "${a:i-1:1}" == "${b:j-1:1}" ]] && cost=0
            cur[j]=$((prev[j-1] + cost))
            (( prev[j] + 1 < cur[j] )) && cur[j]=$((prev[j] + 1))
            (( cur[j-1] + 1 < cur[j] )) && cur[j]=$((cur[j-1] + 1))
        done
        prev=("${cur[@]}")
    done
    EDIT_DIST="${prev[${#b}]}"
}

# Prints the visible action closest to $1, when one is within two edits.
NearestAction() {
    local want="${1,,}" name flags best="" best_dist=3
    while IFS='|' read -r name flags _; do
        [[ "$flags" == *h* ]] && continue
        EditDistance "$want" "$name"
        if (( EDIT_DIST < best_dist )); then
            best_dist=$EDIT_DIST
            best="$name"
        fi
    done < <(EachAction)
    [[ -n "$best" ]] && printf '%s' "$best"
}

# Shown when no action is given: the everyday actions and where to find the rest.
ShortHelp() {
    local -a left=(list ps issue images) right=(up down logs edit)
    local i left_desc
    printf "\n"
    Foot "${e_bold}dc${e_reset} <action> [service] [args]"
    TableNew "llll" "Action" "What it does" "Action" "What it does"
    for i in "${!left[@]}"; do
        ActionLookup "${left[$i]}" || continue
        left_desc="$ACT_DESC"
        ActionLookup "${right[$i]}" || continue
        TableRow "${e_teal}${left[$i]}${e_reset}" "$left_desc" "${e_teal}${right[$i]}${e_reset}" "$ACT_DESC"
    done
    TableEnd
    NextCmd "dc help"
    Foot "$NEXT_TEXT  ${e_dim}every action${e_reset}"
}

while getopts "ha:f:s:e:" options; do
  case "${options}" in
    a) action=${OPTARG} ;;
    f|s) folder=${OPTARG} ;;
    e) envFile=${OPTARG} ;;
    h|*) Help ; exit 0 ;;
  esac
done
shift $((OPTIND-1))
if [[ "${1:-}" == "--" ]]; then
  shift
fi
EXTRA_ARGS=("$@")

RECEIVE_STREAM=""
if [[ "${action:-}" == "receive" || "${action:-}" == "Receive" ]]; then
    RECEIVE_STREAM="$(mktemp)" || exit 1
    trap 'rm -f "$RECEIVE_STREAM"' EXIT
    cat >"$RECEIVE_STREAM" || exit 1
fi

LowerCaseArguments() {
    action="${action,,}"
    # where takes an env var name; keep its case (MEDIA ≠ media).
    if [[ "$action" != "where" ]]; then
        folder="${folder,,}"
    fi
}


CheckEnv() {
    if [ -z "$envFile" ]; then
        envFile="$SCRIPT_WORKING_DIR/.env"
    fi

    if [ ! -f "$envFile" ]; then
        Say bad "Env file does not exist: $envFile"
        exit 1
    fi

    LoadEnvValues "$envFile" settings
}

RequireVar() {
    local name
    for name in "$@"; do
        if [[ -z "${!name}" ]]; then
            Say bad "Variable not set: $name"
            exit 1
        fi
    done
}

CheckEnvVariables() {
    RequireVar COMPOSE_FILE COMPOSE_FILE_DISABLED STUB_FILE APPS
    if [[ -z "${ARCHIVE:-}" ]]; then
        ARCHIVE="$APPS/.archive"
    fi
}

ServiceDirs() {
    local had=0 dir
    shopt -q nullglob && had=1
    shopt -s nullglob
    for dir in "$APPS"/*/; do
        [[ -d "$dir" ]] && printf '%s\n' "$dir"
    done
    [[ "$had" -eq 1 ]] || shopt -u nullglob
}

ArchiveDir() {
    printf '%s\n' "${ARCHIVE%/}"
}

ArchivedServiceDirs() {
    local root had=0 dir
    root="$(ArchiveDir)"
    [[ -d "$root" ]] || return 0
    shopt -q nullglob && had=1
    shopt -s nullglob
    for dir in "$root"/*/; do
        [[ -d "$dir" ]] && printf '%s\n' "$dir"
    done
    [[ "$had" -eq 1 ]] || shopt -u nullglob
}

CheckDockerCompose() {
    [[ ${#DockerCmd[@]} -gt 0 ]] && return 0
    if docker compose version </dev/null &>/dev/null; then
        DockerCmd=(docker compose)
    elif docker-compose version </dev/null &>/dev/null || docker-compose -v </dev/null &>/dev/null; then
        DockerCmd=(docker-compose)
    else
        Say bad "No docker binaries available, exiting."
        exit 1
    fi
}

LoadProjectStatus() {
    local json name status
    local -a names=() statuses=()
    local i

    if [[ "$PROJECT_STATUS_LOADED" -eq 1 ]]; then
        return 0
    fi
    PROJECT_STATUS=()
    PROJECT_STATUS_LOADED=1
    CheckDockerCompose
    json="$("${DockerCmd[@]}" ls -a --format json 2>/dev/null || true)"
    [[ -n "$json" ]] || return 0

    while IFS= read -r name; do
        [[ -n "$name" ]] && names+=("$name")
    done < <(printf '%s\n' "$json" | grep -oE '"Name":[[:space:]]*"[^"]*"' | sed -E 's/^"Name":[[:space:]]*"([^"]*)"$/\1/')
    while IFS= read -r status; do
        [[ -n "$status" ]] && statuses+=("$status")
    done < <(printf '%s\n' "$json" | grep -oE '"Status":[[:space:]]*"[^"]*"' | sed -E 's/^"Status":[[:space:]]*"([^"]*)"$/\1/')

    if [[ ${#names[@]} -ne ${#statuses[@]} ]]; then
        return 0
    fi
    for i in "${!names[@]}"; do
        PROJECT_STATUS["${names[$i]}"]="${statuses[$i]}"
    done
}

CheckStatus() {
    local name="$1"
    local status
    CheckFolderSupplied "$name"
    LoadProjectStatus
    status="${PROJECT_STATUS[$name]:-}"
    if [[ "$status" =~ (running|paused|stopped|exited|restarting|created|dead) ]]; then
        return 0
    fi
    return 1
}

ReturnStatus() {
    local name="$1"
    CheckFolderSupplied "$name"
    LoadProjectStatus
    if [[ -n "${PROJECT_STATUS[$name]:-}" ]]; then
        printf '%s' "${PROJECT_STATUS[$name]}"
    else
        printf '%s' " - "
    fi
}

CheckFolderSupplied() {
    if [ -z "$1" ]; then
        Say bad "Service name not supplied."
        exit 1
    fi
}

CheckFolderSuppliedNoExit() {
    if [ -n "$1" ]; then
        return 0
    else
        return 1
    fi
}

# Action Functions
CheckAction() {
    local renamed nearest
    if [[ -z "${action:-}" ]]; then
        ShortHelp
        exit 1
    fi
    if ! ActionLookup "$action"; then
        if renamed="$(ActionRenamed "$action")"; then
            Say bad "$action is now $renamed."
            Say next "dc $renamed"
            exit 1
        fi
        printf "\n"
        nearest="$(NearestAction "$action")"
        if [[ -n "$nearest" ]]; then
            Panel "$e_red" "${e_red}✘ Unknown action${e_reset}" \
                "${e_bold}${action}${e_reset} is not an action. Did you mean ${e_teal}${nearest}${e_reset}?"
        else
            Panel "$e_red" "${e_red}✘ Unknown action${e_reset}" "${e_bold}${action}${e_reset} is not an action."
        fi
        RUN_ERRORS=$((${RUN_ERRORS:-0} + 1))
        NextCmd "dc help"
        Foot "$NEXT_TEXT"
        exit 1
    fi
    if ! declare -F "$ACT_FN" >/dev/null; then
        Say bad "Unknown handler: $ACT_FN"
        exit 1
    fi
    # Hidden old names (pull, hosts, version) still run so existing cron jobs keep working.
    if [[ "$ACT_FLAGS" == *h* ]] && renamed="$(ActionRenamed "$action")"; then
        Say warn "$action is now $renamed. The old name still works for now."
    fi
    # Older dc.bash passed the first word as -s for actions that take none.
    if [[ "$ACT_FLAGS" != *s* && -n "${folder:-}" && " $ACT_OPTS " == *" $folder "* ]]; then
        EXTRA_ARGS=("$folder" "${EXTRA_ARGS[@]}")
        folder=""
    fi
    # shellcheck disable=SC2086
    "$ACT_FN" $ACT_ARGS
    return 0
}

RunCompose() {
    # A batch over every service prints its own table; one service gets the banner.
    local batch=0
    if [[ -z "${folder:-}" || "$folder" == "all" ]]; then
        case "${1:-}" in
            up|start|stop|restart|pause|unpause|down) batch=1 ;;
        esac
    fi
    [[ "$batch" -eq 1 ]] || Banner "$action"
    RunServices "$folder" "$@" "${EXTRA_ARGS[@]}"
}

# UpdateScript [--check|--force]: options also come from EXTRA_ARGS.
UpdateScript() {
    local arg mode=""
    for arg in "$@" "${EXTRA_ARGS[@]}"; do
        case "$arg" in
            --check|--force)
                if [[ -n "$mode" && "$mode" != "$arg" ]]; then
                    Say bad "Use --check or --force, not both."
                    exit 1
                fi
                mode="$arg"
                ;;
            *)
                Say bad "Update takes --check or --force."
                Say next "dc update"
                Say next "dc update --check"
                Say next "dc update --force"
                exit 1
                ;;
        esac
    done
    Banner "update"
    Say ok "$VERSION"
    case "$mode" in
        --check) CheckVersion check ;;
        --force) Update ;;
        *)
            if NonInteractive; then
                CheckVersion apply
            else
                CheckVersion ask
            fi
            ;;
    esac
}

# Exit 0 when $1 is a higher vMAJOR.MINOR.PATCH than $2.
VersionIsNewer() {
    local left="${1#v}" right="${2#v}"
    local l1=0 l2=0 l3=0 r1=0 r2=0 r3=0
    IFS=. read -r l1 l2 l3 _ <<< "${left}.0.0.0"
    IFS=. read -r r1 r2 r3 _ <<< "${right}.0.0.0"
    [[ "$l1" =~ ^[0-9]+$ && "$l2" =~ ^[0-9]+$ && "$l3" =~ ^[0-9]+$ ]] || return 1
    [[ "$r1" =~ ^[0-9]+$ && "$r2" =~ ^[0-9]+$ && "$r3" =~ ^[0-9]+$ ]] || return 1
    ((10#$l1 > 10#$r1)) && return 0
    ((10#$l1 < 10#$r1)) && return 1
    ((10#$l2 > 10#$r2)) && return 0
    ((10#$l2 < 10#$r2)) && return 1
    ((10#$l3 > 10#$r3))
}

CheckVersion() {
    local mode="$1"
    local answer head line

    LATEST_RELEASE=""
    LATEST_CHANGES=""
    head="$(curl -fsS -r 0-200 "$GITHUB_RAWURL" 2>/dev/null || true)"
    while IFS= read -r line; do
        line="${line//$'\r'/}"
        case "$line" in
            VERSION=*)
                LATEST_RELEASE="${line#VERSION=}"
                LATEST_RELEASE="${LATEST_RELEASE//\"/}"
                ;;
            "### ChangeNotes: "*) LATEST_CHANGES="${line#"### ChangeNotes: "}" ;;
        esac
    done <<< "$head"

    if [[ -z "$LATEST_RELEASE" ]]; then
        Say warn "Could not check for updates."
        return 1
    fi

    if [[ "$VERSION" == "$LATEST_RELEASE" ]] || ! VersionIsNewer "$LATEST_RELEASE" "$VERSION"; then
        Say ok "Already up to date."
        return 0
    fi

    Say warn "New version available: $VERSION → $LATEST_RELEASE"
    [[ -n "$LATEST_CHANGES" ]] && Say info "Change notes: $LATEST_CHANGES"
    case "$mode" in
        apply)
            Update
            return
            ;;
        check)
            Say next "dc update"
            return 0
            ;;
    esac
    answer="$(Ask "Would you like to update? [y/N]")"
    [[ "$answer" =~ ^[yY] ]] && Update
}

DownloadFile() {
  local url="$1"
  local dest="$2"
  if [[ -n "$(builtin type -P curl)" ]]; then
    curl -fsSL "$url" -o "$dest"
    return $?
  elif [[ -n "$(builtin type -P wget)" ]]; then
    wget -q "$url" -O "$dest"
    return $?
  fi
  return 127
}

RelaunchUpdated() {
  local -a args=("-a" "update")
  local i n
  n=${#SCRIPT_ARGS[@]}
  i=0
  while [[ "$i" -lt "$n" ]]; do
    if [[ "${SCRIPT_ARGS[$i]}" == "-e" && $((i + 1)) -lt "$n" ]]; then
      args+=("-e" "${SCRIPT_ARGS[$((i + 1))]}")
    fi
    i=$((i + 1))
  done
  args+=("--" "--check")
  # A scheduled run keeps one ▶ … ■ block across the relaunch.
  [[ -n "${RUN_START:-}" ]] && export COMPOSE_RUN_START="$RUN_START"
  exec "$SCRIPT_PATH" "${args[@]}"
  exit 1
}

# Directory for .bak files next to a path (…/.backup).
BackupDirFor() {
    local file="$1"
    printf '%s/.backup\n' "$(dirname "$file")"
}

# Path for a backup copy: dir/.backup/basename.bak
BackupPathFor() {
    local file="$1"
    local bdir
    bdir="$(BackupDirFor "$file")"
    mkdir -p "$bdir" || return 1
    printf '%s/%s.bak\n' "$bdir" "$(basename "$file")"
}

# Prefer .backup/name.bak; fall back to legacy name.bak beside the file.
ResolveBackupPath() {
    local file="$1"
    local modern legacy
    modern="$(BackupDirFor "$file")/$(basename "$file").bak"
    legacy="${file}.bak"
    if [[ -f "$modern" ]]; then
        printf '%s\n' "$modern"
        return 0
    fi
    if [[ -f "$legacy" ]]; then
        printf '%s\n' "$legacy"
        return 0
    fi
    printf '%s\n' "$modern"
    return 1
}

UpdateCurl() {
  local -a repo_files=(
    compose.sh
    dc.bash
    README.md
    DOCS.md
    CHANGELOG.md
    docker-compose.yml
    .env.example
    .gitignore
    LICENSE
  )
  local -a tmps=()
  local name tmp dest bak i

  if [[ -z "$(builtin type -P curl)" && -z "$(builtin type -P wget)" ]]; then
    Say bad "curl/wget not available. Download the update manually: $GITHUB"
    return
  fi

  Say info "Downloading the update."

  for name in "${repo_files[@]}"; do
    tmp="$(mktemp)" || { [[ ${#tmps[@]} -gt 0 ]] && rm -f "${tmps[@]}"; return; }
    tmps+=("$tmp")
    if ! DownloadFile "$GITHUB_RAW_BASE/$name" "$tmp"; then
      rm -f "${tmps[@]}"
      Say bad "Download failed for $name. No files were changed."
      return
    fi
  done

  for name in "${repo_files[@]}"; do
    dest="$SCRIPT_WORKING_DIR/$name"
    if [[ -f "$dest" ]]; then
      bak="$(BackupPathFor "$dest")" || {
        rm -f "${tmps[@]}"
        Say bad "Could not create backup folder. No files were changed."
        return
      }
      if ! cp "$dest" "$bak"; then
        rm -f "${tmps[@]}"
        Say bad "Could not back up $name. No files were changed."
        return
      fi
    fi
  done

  for i in "${!repo_files[@]}"; do
    name="${repo_files[$i]}"
    dest="$SCRIPT_WORKING_DIR/$name"
    if ! cp "${tmps[$i]}" "$dest"; then
      for name in "${repo_files[@]}"; do
        dest="$SCRIPT_WORKING_DIR/$name"
        bak="$(ResolveBackupPath "$dest" 2>/dev/null || true)"
        if [[ -n "$bak" && -f "$bak" ]]; then
          cp "$bak" "$dest"
        fi
      done
      rm -f "${tmps[@]}"
      Say bad "Could not install the update."
      return
    fi
  done

  chmod +x "$SCRIPT_PATH"
  rm -f "${tmps[@]}"
  Say ok "Updated."
  RelaunchUpdated
}

Update() {
  local repo_url="" before="" after=""
  if [[ -n "$(builtin type -P git)" ]]; then
    repo_url="$(git -C "$SCRIPT_WORKING_DIR" remote get-url origin 2>/dev/null || true)"
  fi
  if [[ "$repo_url" == *causefx/compose* ]]; then
    Say info "Pulling the latest version."
    before="$(git -C "$SCRIPT_WORKING_DIR" rev-parse HEAD 2>/dev/null || true)"
    if ! git -C "$SCRIPT_WORKING_DIR" pull --force; then
      Say bad "Git error, manually pull/clone."
      return
    fi
    after="$(git -C "$SCRIPT_WORKING_DIR" rev-parse HEAD 2>/dev/null || true)"
    if [[ -n "$before" && "$before" == "$after" ]]; then
      Say ok "Already on the latest version."
      return 0
    fi
    Say ok "Updated."
    RelaunchUpdated
  fi
  UpdateCurl
}

# Exit 0 when the folder has a service env file (same filter as EnvFilesInDir, no subshell).
HasServiceEnv() {
    local dir="${1%/}" f had=0 rc=1
    shopt -q nullglob && had=1
    shopt -s nullglob
    for f in "$dir"/.env "$dir"/.env.* "$dir"/*.env; do
        [[ -f "$f" ]] || continue
        case "$f" in
            *.bak|*.example|*.sample|*.swp|*~) continue ;;
        esac
        [[ -n "${envFile:-}" && "$f" -ef "$envFile" ]] && continue
        rc=0
        break
    done
    [[ "$had" -eq 1 ]] || shopt -u nullglob
    return "$rc"
}

# Reads a compose ls status such as "restarting(1), running(2)" and sets
# HEALTH_KIND (ok, degraded, down, none), HEALTH_UP ("2/3"), and HEALTH_REST
# ("1 restarting": every state that is not running).
ServiceHealth() {
    local status="$1" part word n run=0 total=0
    local -a parts=()
    HEALTH_KIND=none HEALTH_UP="-" HEALTH_REST=""
    IFS=',' read -r -a parts <<< "$status"
    for part in "${parts[@]}"; do
        part="${part#"${part%%[![:space:]]*}"}"
        [[ "$part" =~ ^([a-z]+)\(([0-9]+)\)$ ]] || continue
        word="${BASH_REMATCH[1]}"
        n="${BASH_REMATCH[2]}"
        total=$((total + n))
        if [[ "$word" == running ]]; then
            run=$((run + n))
        else
            HEALTH_REST+="${HEALTH_REST:+, }$n $word"
        fi
    done
    (( total > 0 )) || return 0
    HEALTH_UP="$run/$total"
    if (( run == total )); then
        HEALTH_KIND=ok
    elif (( run == 0 )); then
        HEALTH_KIND=down
    else
        HEALTH_KIND=degraded
    fi
}

List() {
    local dir path status env_label env_cell row kind off notes attention=0 foot
    local -a names=() en_rows=() dis_rows=() ar_rows=()
    LoadProjectStatus
    while IFS= read -r dir; do
        path="${dir%/}"
        path="${path##*/}"
        status="${PROJECT_STATUS[$path]:-}"
        [[ -n "$status" ]] || status="no container"
        env_label="-"
        HasServiceEnv "$dir" && env_label="yes"
        if [ -f "$dir/$COMPOSE_FILE" ]; then
            off="$(DisabledApps "$dir/$COMPOSE_FILE" | tr '\n' ' ')"
            en_rows+=("enabled|$path|$env_label|$status|${off% }")
            names+=("$path")
        fi
        if [ -f "$dir/$COMPOSE_FILE_DISABLED" ]; then
            off="$(DisabledApps "$dir/$COMPOSE_FILE_DISABLED" | tr '\n' ' ')"
            dis_rows+=("disabled|$path|$env_label|$status|${off% }")
            names+=("$path")
        fi
    done < <(ServiceDirs)
    while IFS= read -r dir; do
        [[ -n "$dir" ]] || continue
        path="${dir%/}"
        path="${path##*/}"
        env_label="-"
        HasServiceEnv "$dir" && env_label="yes"
        ar_rows+=("archived|$path|$env_label|archived")
        names+=("$path")
    done < <(ArchivedServiceDirs)
    if [[ ${#names[@]} -eq 0 ]]; then
        Say info "No services."
        return
    fi
    printf "\n"
    TableNew "llrll" "Service" "Status" "Up" "Env" "Notes"
    for row in "${en_rows[@]}"; do
        IFS='|' read -r kind path env_label status off <<<"$row"
        env_cell="${e_dim}-${e_reset}"
        [[ "$env_label" == "yes" ]] && env_cell="yes"
        notes=""
        [[ -n "$off" ]] && notes="${e_dim}off: ${off// /, }${e_reset}"
        ServiceHealth "$status"
        case "$HEALTH_KIND" in
            ok)
                TableRow "${e_green}✔${e_reset} $path" "${e_green}running${e_reset}" "$HEALTH_UP" "$env_cell" "$notes"
                ;;
            degraded)
                attention=$((attention + 1))
                TableRow "${e_yellow}!${e_reset} $path" "${e_yellow}degraded${e_reset}" "$HEALTH_UP" "$env_cell" \
                    "${e_yellow}${HEALTH_REST}${e_reset}${notes:+ $notes}"
                ;;
            down)
                attention=$((attention + 1))
                TableRow "${e_red}✘${e_reset} $path" "${e_red}down${e_reset}" "$HEALTH_UP" "$env_cell" \
                    "${e_red}${HEALTH_REST}${e_reset}${notes:+ $notes}"
                ;;
            *)
                TableRow "${e_teal}·${e_reset} $path" "${e_dim}no container${e_reset}" "${e_dim}-${e_reset}" "$env_cell" "$notes"
                ;;
        esac
    done
    [[ ${#dis_rows[@]} -gt 0 || ${#ar_rows[@]} -gt 0 ]] && TableRule
    for row in "${dis_rows[@]}"; do
        IFS='|' read -r kind path env_label status off <<<"$row"
        # A disabled service should have no containers; say so when it does.
        notes=""
        [[ "$status" != "no container" ]] && notes="${e_yellow}still has containers: ${status}${e_reset}"
        TableRow "${e_dim}○ ${path}${e_reset}" "${e_dim}disabled${e_reset}" "${e_dim}-${e_reset}" "${e_dim}${env_label}${e_reset}" "$notes"
    done
    for row in "${ar_rows[@]}"; do
        IFS='|' read -r kind path env_label status off <<<"$row"
        TableRow "${e_dim}▢ ${path}${e_reset}" "${e_dim}archived${e_reset}" "${e_dim}-${e_reset}" "${e_dim}${env_label}${e_reset}" ""
    done
    TableEnd
    foot="${#en_rows[@]} enabled · ${#dis_rows[@]} disabled · ${#ar_rows[@]} archived"
    if [[ "$attention" -gt 0 ]]; then
        NextCmd "dc issue"
        foot+="    ${e_yellow}${attention} need attention${e_reset} $NEXT_TEXT"
    fi
    Foot "$foot"
}

# Toggle <enable|disable>: the whole service, or one app when an app name
# follows it (dc disable media worker).
Toggle() {
    local action="$1"
    if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
        if [[ ${#EXTRA_ARGS[@]} -gt 1 ]]; then
            Say bad "Give one app at a time."
            Say next "dc $action ${folder:-<service>} ${EXTRA_ARGS[0]}"
            exit 1
        fi
        ToggleApp "$action" "${folder:-}" "${EXTRA_ARGS[0]}"
        return
    fi
    ToggleService "$action" "${folder:-}"
}

ToggleService() {
    local action="$1"
    local folder="${2:-$folder}"
    local fileName newFileName removeAnswer off
    CheckFolderSupplied "$folder"
    if ! ValidServiceName "$folder"; then
        Say bad "Invalid service name."
        exit 1
    fi
    if [[ "$action" == "enable" ]]; then
        fileName="$COMPOSE_FILE_DISABLED"
        newFileName="$COMPOSE_FILE"
    else
        fileName="$COMPOSE_FILE"
        newFileName="$COMPOSE_FILE_DISABLED"
    fi
    RequireComposeFile "$APPS/$folder"

    if [[ -f "$APPS/$folder/$fileName" ]]; then
        if [[ "$action" == "disable" ]] && CheckStatus "$folder"; then
            removeAnswer="$(Ask "Service is running. Stop and remove it? [y/N]")"
            if [[ "$removeAnswer" != [yY] ]]; then
                Say info "Left $folder enabled so dc can still manage its containers."
                return 0
            fi
            Say warn "Stopping and removing containers."
            if ! RunOneCompose "$APPS/$folder/$COMPOSE_FILE" down; then
                Say bad "Could not stop $folder. Left it enabled."
                exit 1
            fi
            Say ok "$folder stopped and removed"
        fi
        if ! mv -- "$APPS/$folder/$fileName" "$APPS/$folder/$newFileName"; then
            Say bad "Could not rename the compose file."
            exit 1
        fi
    fi
    if [[ "$action" == "enable" ]]; then
        Say ok "$folder enabled"
        off="$(DisabledApps "$APPS/$folder/$COMPOSE_FILE" | tr '\n' ' ')"
        if [[ -n "$off" ]]; then
            Say info "Apps still off: ${off% }"
            Say next "dc enable $folder ${off%% *}"
        fi
        Say next "dc up $folder"
    else
        Say ok "$folder disabled"
    fi
}

ListArchived() {
    local dir path env_label env_color width i
    local -a names=() envs=()

    while IFS='|' read -r path env_label; do
        [[ -n "$path" ]] || continue
        names+=("$path")
        envs+=("$env_label")
    done < <(
        while IFS= read -r dir; do
            [[ -n "$dir" ]] || continue
            path="${dir%/}"
            path="${path##*/}"
            if HasServiceEnv "$dir"; then
                printf '%s|yes\n' "$path"
            else
                printf '%s|-\n' "$path"
            fi
        done < <(ArchivedServiceDirs) | LC_ALL=C sort -t '|' -k1,1
    )
    if [[ ${#names[@]} -eq 0 ]]; then
        Say info "No archived services."
        Say info "Archive root: $(ArchiveDir)"
        return 0
    fi
    printf "\n"
    TableNew "ll" "Service" "Env"
    for i in "${!names[@]}"; do
        env_label="${e_dim}-${e_reset}"
        [[ "${envs[$i]}" == "yes" ]] && env_label="yes"
        TableRow "${e_dim}▢${e_reset} ${names[$i]}" "$env_label"
    done
    TableEnd
    NextCmd "dc unarchive ${names[0]}"
    Foot "${#names[@]} archived · ${e_dim}$(ArchiveDir)${e_reset}    $NEXT_TEXT"
}

ArchiveOne() {
    local name="$1" mode="${2:-}"
    local src dest root answer enabled=0

    if ! ValidServiceName "$name"; then
        Say bad "Archive needs a service name."
        Say next "dc archive plex"
        Say next "dc archive all"
        return 1
    fi
    src="$APPS/$name"
    root="$(ArchiveDir)"
    dest="$root/$name"
    if [[ -d "$dest" && ! -d "$src" ]]; then
        Say info "Already archived: $name"
        Say next "dc unarchive $name"
        return 1
    fi
    if [[ ! -d "$src" ]]; then
        Say bad "Service does not exist."
        return 1
    fi
    if [[ -e "$dest" ]]; then
        Say bad "Archive already has $name."
        return 1
    fi
    if [[ -f "$src/$COMPOSE_FILE" ]]; then
        enabled=1
        if CheckStatus "$name"; then
            Say bad "Service is up. Stop it before archiving."
            Say next "dc down $name"
            Say next "dc disable $name"
            return 1
        fi
        if [[ "$mode" != "noask" ]]; then
            answer="$(Ask "Service is enabled but down. Disable and archive $name? [y/N]")"
            if [[ "$answer" != [yY] ]]; then
                Say info "Left $name enabled."
                return 0
            fi
        fi
        if ! mv -- "$src/$COMPOSE_FILE" "$src/$COMPOSE_FILE_DISABLED"; then
            Say bad "Could not disable $name."
            return 1
        fi
        Say warn "Service disabled."
    elif [[ ! -f "$src/$COMPOSE_FILE_DISABLED" ]]; then
        Say bad "Service has no disabled compose file."
        return 1
    elif [[ "$mode" != "noask" ]]; then
        answer="$(Ask "Archive disabled service $name? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left $name in place."
            return 0
        fi
    fi
    mkdir -p "$root" || {
        Say bad "Could not create archive directory."
        return 1
    }
    if ! mv -- "$src" "$dest"; then
        Say bad "Could not move $name to archive."
        return 1
    fi
    Say ok "Archived $name."
    [[ "$mode" == "noask" ]] || Say next "dc unarchive $name"
    return 0
}

UnarchiveOne() {
    local name="$1" mode="${2:-}"
    local src dest root answer

    if ! ValidServiceName "$name"; then
        Say bad "Unarchive needs a service name."
        Say next "dc unarchive plex"
        Say next "dc unarchive all"
        return 1
    fi
    root="$(ArchiveDir)"
    src="$root/$name"
    dest="$APPS/$name"
    if [[ ! -d "$src" ]]; then
        Say bad "Archived service does not exist."
        return 1
    fi
    if [[ -e "$dest" ]]; then
        Say bad "Service already exists under APPS: $name"
        return 1
    fi
    if [[ "$mode" != "noask" ]]; then
        answer="$(Ask "Unarchive $name as disabled? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left $name archived."
            return 0
        fi
    fi
    mkdir -p "$APPS" || {
        Say bad "Could not use APPS directory."
        return 1
    }
    if ! mv -- "$src" "$dest"; then
        Say bad "Could not move $name back to APPS."
        return 1
    fi
    Say ok "Unarchived $name (still disabled)."
    [[ "$mode" == "noask" ]] || Say next "dc enable $name"
    return 0
}

# BulkServiceAction <one_fn> <done_word> <question> <empty_msg> <names...>
# Asks once, then runs "<one_fn> <name> noask" for each name.
BulkServiceAction() {
    local fn="$1" done_word="$2" question="$3" empty_msg="$4"
    shift 4
    local name answer ok=0 fail=0
    if [[ $# -eq 0 ]]; then
        Say info "$empty_msg"
        return 0
    fi
    Say info "$# service(s)"
    answer="$(Ask "$question [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left services in place."
        return 0
    fi
    for name in "$@"; do
        if "$fn" "$name" noask; then
            ok=$((ok + 1))
        else
            fail=$((fail + 1))
        fi
    done
    Say info "$ok $done_word · $fail skipped"
}

Archive() {
    local dir name
    local -a targets=()

    if [[ -z "${folder:-}" ]]; then
        ListArchived
        return 0
    fi
    Banner "archive"
    if [[ "$folder" != "all" ]]; then
        ArchiveOne "$folder"
        return
    fi
    while IFS= read -r dir; do
        name="${dir%/}"
        name="${name##*/}"
        [[ -f "$dir/$COMPOSE_FILE_DISABLED" && ! -f "$dir/$COMPOSE_FILE" ]] && targets+=("$name")
    done < <(ServiceDirs)
    BulkServiceAction ArchiveOne archived "Archive all disabled services?" \
        "No disabled services to archive." "${targets[@]}"
}

Unarchive() {
    local dir name
    local -a targets=()

    if [[ -z "${folder:-}" ]]; then
        ListArchived
        return 0
    fi
    Banner "unarchive"
    if [[ "$folder" != "all" ]]; then
        UnarchiveOne "$folder"
        return
    fi
    while IFS= read -r dir; do
        [[ -n "$dir" ]] || continue
        name="${dir%/}"
        name="${name##*/}"
        targets+=("$name")
    done < <(ArchivedServiceDirs)
    BulkServiceAction UnarchiveOne unarchived "Unarchive all as disabled?" \
        "No archived services." "${targets[@]}"
}

# Sets CHILD_DIR to the real path of parent/name when it is a directory that
# resolves inside parent (no symlink escape). Exit 1 otherwise.
SafeChildDir() {
    local parent="$1" name="$2" real_parent target
    CHILD_DIR=""
    [[ -n "$name" && "$name" != *"/"* && "$name" != *".."* && "$name" != "." ]] || return 1
    [[ -d "$parent/$name" ]] || return 1
    real_parent="$(cd -P "$parent" && pwd -P)" || return 1
    target="$(cd -P "$parent/$name" && pwd -P)" || return 1
    [[ "$target" == "$real_parent"/* ]] || return 1
    CHILD_DIR="$target"
}

# Prints the real path of an APPS service folder, with errors on stderr.
ServiceDir() {
    local name="$1"
    if [[ -z "$name" || "$name" == *"/"* || "$name" == *".."* || "$name" == "." ]]; then
        Say baderr "Invalid service name."
        return 1
    fi
    if [[ ! -d "$APPS" ]]; then
        Say baderr "APPS directory does not exist."
        return 1
    fi
    if [[ ! -d "$APPS/$name" ]]; then
        Say baderr "Service does not exist."
        return 1
    fi
    if ! SafeChildDir "$APPS" "$name"; then
        Say baderr "Refusing to use a path outside $APPS."
        return 1
    fi
    printf '%s\n' "$CHILD_DIR"
}

# Prints: /abs/path|apps   or   /abs/path|archive
# Prefers APPS when both somehow exist.
ResolveServiceRoot() {
    local name="$1"
    if [[ -d "${APPS:-}/$name" ]]; then
        SafeChildDir "$APPS" "$name" || return 1
        printf '%s|apps\n' "$CHILD_DIR"
        return 0
    fi
    SafeChildDir "$(ArchiveDir)" "$name" || return 1
    printf '%s|archive\n' "$CHILD_DIR"
}

# Sets SVC_COMPOSE to the enabled compose file in a service folder, else the
# disabled one, and SVC_ENABLED to 1 or 0. Exit 1 when neither exists.
FindComposeFile() {
    local root="${1%/}"
    SVC_COMPOSE=""
    SVC_ENABLED=0
    if [[ -f "$root/$COMPOSE_FILE" ]]; then
        SVC_COMPOSE="$root/$COMPOSE_FILE"
        SVC_ENABLED=1
        return 0
    fi
    if [[ -f "$root/$COMPOSE_FILE_DISABLED" ]]; then
        SVC_COMPOSE="$root/$COMPOSE_FILE_DISABLED"
        return 0
    fi
    return 1
}

ServiceComposeFile() {
    FindComposeFile "$1" || return 1
    printf '%s\n' "$SVC_COMPOSE"
}

# FindComposeFile, or say the service does not exist and exit 1.
RequireComposeFile() {
    FindComposeFile "$1" && return 0
    Say bad "Service does not exist."
    exit 1
}

Remove() {
    local name="${1:-$folder}"
    local target compose_file="" removeAnswer removeAnswerConfirm

    CheckFolderSupplied "$name"
    if ! target="$(ServiceDir "$name")"; then
        exit 1
    fi
    Banner "remove"
    Say warn "Removing service folder: $target"

    FindComposeFile "$target" && compose_file="$SVC_COMPOSE"
    if [[ -n "$compose_file" ]] && CheckStatus "$name"; then
        Say warn "Service is running. Stopping it now."
        RunOneCompose "$compose_file" down
    fi

    removeAnswer="$(Ask "Delete the service folder $target? [y/N]")"
    if [[ "$removeAnswer" == [yY] ]]; then
        removeAnswerConfirm="$(Ask "This cannot be undone. Delete it? [y/N]")"
        if [[ "$removeAnswerConfirm" == [yY] ]]; then
            Say warn "Deleting folder."
            rm -r -- "$target"
            Say ok "Folder deleted."
        else
            Say info "Keeping folder."
        fi
    else
        Say info "Keeping folder."
    fi
}

# Folder name → ENV prefix (paperless-ngx → PAPERLESS_NGX).
ServiceEnvPrefix() {
    local n="$1"
    n="${n^^}"
    n="${n//-/_}"
    printf '%s\n' "$n"
}

declare -A IDX_CREFS=() IDX_EREFS=() IDX_DEFS=() IDX_STATE=()
IDX_NAMES=()
IDX_LOADED=0

# Every key assigned in an env file (no filtering), one awk pass.
EnvFileDefinedKeys() {
    [[ -f "$1" ]] || return 0
    awk '
        {
            sub(/\r$/, "")
            sub(/^[[:space:]]+/, "")
            sub(/^export[[:space:]]+/, "")
            if (match($0, /^[A-Za-z_][A-Za-z0-9_]*=/)) print substr($0, 1, RLENGTH - 1)
        }
    ' "$1"
}

IndexOneService() {
    local dir="${1%/}" loc="$2"
    local name compose_file state f
    local -a crefs=() erefs=() defs=() part=()
    name="${dir##*/}"
    [[ -n "${IDX_STATE[$name]+x}" ]] && return 0
    FindComposeFile "$dir" || return 0
    compose_file="$SVC_COMPOSE"
    state=disabled
    [[ "$SVC_ENABLED" -eq 1 ]] && state=enabled
    [[ "$loc" == "archive" ]] && state=archived
    mapfile -t crefs < <(ComposeVarNames "$compose_file")
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        mapfile -t part < <(EnvFileRefNames "$f")
        erefs+=("${part[@]}")
        mapfile -t part < <(EnvFileDefinedKeys "$f")
        defs+=("${part[@]}")
    done < <(EnvFilesInDir "$dir")
    IDX_NAMES+=("$name")
    IDX_STATE["$name"]="$state"
    IDX_CREFS["$name"]=" ${crefs[*]} "
    IDX_EREFS["$name"]=" ${erefs[*]} "
    IDX_DEFS["$name"]=" ${defs[*]} "
}

# One pass over every service (APPS, then ARCHIVE): compose refs, env-value
# refs, and defined env keys. Look keys up with " $key " matches.
BuildServiceIndex() {
    local dir
    [[ "$IDX_LOADED" -eq 1 ]] && return 0
    IDX_LOADED=1
    while IFS= read -r dir; do
        [[ -n "$dir" ]] && IndexOneService "$dir" apps
    done < <(ServiceDirs)
    while IFS= read -r dir; do
        [[ -n "$dir" ]] && IndexOneService "$dir" archive
    done < <(ArchivedServiceDirs)
}

# Print other service names that reference or define $key (skip $self folder).
VarExternalUsers() {
    local key="$1" self="$2" name
    BuildServiceIndex
    for name in "${IDX_NAMES[@]}"; do
        [[ "$name" == "$self" ]] && continue
        if [[ "${IDX_CREFS[$name]}" == *" $key "* || "${IDX_EREFS[$name]}" == *" $key "* || "${IDX_DEFS[$name]}" == *" $key "* ]]; then
            printf '%s\n' "$name"
        fi
    done
}

# Keys in project + this service env files starting with PREFIX_.
CollectPrefixedEnvKeys() {
    local prefix="$1" compose_file="$2"
    local file line key
    local -A seen=()

    ScanFile() {
        local f="$1"
        [[ -f "$f" ]] || return 0
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line//$'\r'/}"
            [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
            key="${BASH_REMATCH[1]}"
            [[ "$key" == "${prefix}_"* ]] || continue
            [[ -n "${seen[$key]+x}" ]] && continue
            seen["$key"]=1
            printf '%s\n' "$key"
        done < "$f"
    }

    if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
        ScanFile "$envFile"
    fi
    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        ScanFile "$file"
    done < <(ServiceEnvFiles "$compose_file")
}

ReplaceEnvKeyInText() {
    local text="$1" oldk="$2" newk="$3"
    local result="" rest match
    rest="$text"
    while [[ -n "$rest" ]]; do
        if [[ "$rest" == \$\$* ]]; then
            result+='$$'
            rest="${rest:2}"
            continue
        fi
        if [[ "$rest" =~ ^\$\{$oldk\} ]]; then
            result+="\${${newk}}"
            rest="${rest:$((${#oldk} + 3))}"
            continue
        fi
        if [[ "$rest" =~ ^\$$oldk([^A-Za-z0-9_]|$) ]]; then
            match="${BASH_REMATCH[0]}"
            result+="\$${newk}${match:$((${#oldk} + 1))}"
            rest="${rest:${#match}}"
            continue
        fi
        result+="${rest:0:1}"
        rest="${rest:1}"
    done
    printf '%s' "$result"
}

RewriteEnvKeyInFile() {
    local file="$1" oldk="$2" newk="$3"
    local tmp line pre key val
    [[ -f "$file" ]] || return 0
    tmp="$(mktemp)" || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        if [[ "$line" =~ ^([[:space:]]*)([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            pre="${BASH_REMATCH[1]}"
            key="${BASH_REMATCH[2]}"
            val="${BASH_REMATCH[3]}"
            [[ "$key" == "$oldk" ]] && key="$newk"
            val="$(ReplaceEnvKeyInText "$val" "$oldk" "$newk")"
            printf '%s%s=%s\n' "$pre" "$key" "$val" >>"$tmp"
        else
            printf '%s\n' "$line" >>"$tmp"
        fi
    done < "$file"
    mv "$tmp" "$file"
}

RemoveEnvKeyInFile() {
    local file="$1" want="$2"
    local tmp line key
    [[ -f "$file" ]] || return 0
    tmp="$(mktemp)" || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)= ]]; then
            key="${BASH_REMATCH[1]}"
            [[ "$key" == "$want" ]] && continue
        fi
        printf '%s\n' "$line" >>"$tmp"
    done < "$file"
    mv "$tmp" "$file"
}

RewriteComposeServiceName() {
    local file="$1" old="$2" new="$3"
    local tmp line indent key raw q
    [[ -f "$file" ]] || return 0
    tmp="$(mktemp)" || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        line="${line//\$\{APPS\}\/${old}/\$\{APPS\}\/${new}}"
        if [[ "$line" =~ ^([[:space:]]*)(name|container_name|hostname):[[:space:]]*(.*)$ ]]; then
            indent="${BASH_REMATCH[1]}"
            key="${BASH_REMATCH[2]}"
            raw="${BASH_REMATCH[3]}"
            raw="${raw%"${raw##*[![:space:]]}"}"
            q=""
            if [[ "$raw" == \"*\" && "$raw" == *\" ]]; then
                q='"'
                raw="${raw:1:${#raw}-2}"
            elif [[ "$raw" == \'*\' && "$raw" == *\' ]]; then
                q="'"
                raw="${raw:1:${#raw}-2}"
            fi
            if [[ "$raw" == "$old" ]]; then
                printf '%s%s: %s%s%s\n' "$indent" "$key" "$q" "$new" "$q" >>"$tmp"
                continue
            fi
        fi
        printf '%s\n' "$line" >>"$tmp"
    done < "$file"
    mv "$tmp" "$file"
}

RewriteComposeEnvKeys() {
    local file="$1"
    shift
    local tmp line oldk newk pair
    local -a pairs=("$@")
    [[ -f "$file" ]] || return 0
    [[ ${#pairs[@]} -eq 0 ]] && return 0
    tmp="$(mktemp)" || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        for pair in "${pairs[@]}"; do
            oldk="${pair%%=*}"
            newk="${pair#*=}"
            line="$(ReplaceEnvKeyInText "$line" "$oldk" "$newk")"
        done
        printf '%s\n' "$line" >>"$tmp"
    done < "$file"
    mv "$tmp" "$file"
}

Rename() {
    local old new resolved loc src dest parent compose_file enabled=0 answer run_state
    local old_prefix new_prefix key new_key line ef
    local -a env_rename=() env_skip=() skipped=() external=()
    local -a rewrite_pairs=()

    Banner "rename"
    old="${folder:-}"
    new="${EXTRA_ARGS[0]:-}"
    new="${new,,}"
    if ! ValidServiceName "$old"; then
        Say bad "Rename needs the current service name."
        Say next "dc rename old-name new-name"
        exit 1
    fi
    if [[ ${#EXTRA_ARGS[@]} -ne 1 ]] || ! ValidServiceName "$new"; then
        Say bad "Rename needs one new service name."
        Say next "dc rename old-name new-name"
        exit 1
    fi
    if [[ "$old" == "$new" ]]; then
        Say info "Names are the same."
        return 0
    fi
    if ! resolved="$(ResolveServiceRoot "$old")"; then
        Say bad "Service does not exist."
        exit 1
    fi
    src="${resolved%%|*}"
    loc="${resolved##*|}"
    if [[ "$loc" == "archive" ]]; then
        parent="$(ArchiveDir)"
    else
        parent="$APPS"
    fi
    dest="$parent/$new"
    if [[ -e "$APPS/$new" || -e "$(ArchiveDir)/$new" ]]; then
        Say bad "Target name already exists."
        exit 1
    fi
    if ! compose_file="$(ServiceComposeFile "$src")"; then
        Say bad "Service does not exist."
        exit 1
    fi
    [[ -f "$src/$COMPOSE_FILE" ]] && enabled=1

    old_prefix="$(ServiceEnvPrefix "$old")"
    new_prefix="$(ServiceEnvPrefix "$new")"
    BuildServiceIndex
    LoadEnvMap "$compose_file"
    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        new_key="${new_prefix}_${key#"${old_prefix}_"}"
        if [[ "$new_key" == "$key" ]]; then
            continue
        fi
        external=()
        while IFS= read -r line; do
            [[ -n "$line" ]] && external+=("$line")
        done < <(VarExternalUsers "$key" "$old")
        if [[ ${#external[@]} -gt 0 ]]; then
            env_skip+=("$key")
            Say warn "$key also used in: ${external[*]}"
            continue
        fi
        if [[ -n "${ENV_MAP_LINE[$new_key]:-}" ]]; then
            Say warn "Skip $key → $new_key · target key already set."
            env_skip+=("$key")
            continue
        fi
        env_rename+=("$key|$new_key")
    done < <(CollectPrefixedEnvKeys "$old_prefix" "$compose_file" | LC_ALL=C sort -u)

    while IFS= read -r line; do
        [[ -n "$line" ]] && skipped+=("$line")
    done < <(SkippedMounts "$compose_file" "$src")

    Say info "From: $src ($loc)"
    Say info "To:   $dest"
    if [[ "$enabled" -eq 1 ]]; then
        Say info "State: enabled → will end disabled"
    elif [[ "$loc" == "archive" ]]; then
        Say info "State: archived"
    else
        Say info "State: disabled"
    fi
    Say info "Compose: rewrite name paths"
    if [[ ${#env_rename[@]} -gt 0 ]]; then
        Say info "Env keys that can rename (${#env_rename[@]}):"
        for line in "${env_rename[@]}"; do
            printf "    %s → %s\n" "${line%%|*}" "${line#*|}"
        done
    fi
    if [[ ${#env_skip[@]} -gt 0 ]]; then
        Say warn "Env keys left unchanged if renamed: ${env_skip[*]}"
        Say next "dc where KEY"
    fi
    if [[ ${#skipped[@]} -gt 0 ]]; then
        Say warn "Outside mounts stay as written:"
        printf '    %s\n' "${skipped[@]}"
    fi
    if [[ ${#env_rename[@]} -gt 0 ]]; then
        answer="$(Ask "Also rename env keys ${old_prefix}_ → ${new_prefix}_? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            env_rename=()
            Say info "Keeping env key names."
        fi
    fi
    answer="$(Ask "Rename $old to $new? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left $old unchanged."
        return 0
    fi

    if [[ "$enabled" -eq 1 && "$loc" == "apps" ]]; then
        run_state="$(ReturnStatus "$old")"
        run_state="${run_state,,}"
        if [[ "$run_state" == *running* || "$run_state" == *restarting* || "$run_state" == *paused* ]]; then
            Say warn "Stopping $old."
            RunOneCompose "$compose_file" down || {
                Say bad "Could not stop $old."
                exit 1
            }
        fi
        if [[ -f "$src/$COMPOSE_FILE" ]]; then
            mv -- "$src/$COMPOSE_FILE" "$src/$COMPOSE_FILE_DISABLED" || {
                Say bad "Could not disable $old before rename."
                exit 1
            }
            compose_file="$src/$COMPOSE_FILE_DISABLED"
            Say warn "Disabled $old."
        fi
    fi

    if ! mv -- "$src" "$dest"; then
        Say bad "Could not move folder to $new."
        exit 1
    fi
    compose_file="$(ServiceComposeFile "$dest")" || {
        Say bad "Renamed folder but compose file is missing."
        exit 1
    }

    RewriteComposeServiceName "$compose_file" "$old" "$new"
    for line in "${env_rename[@]}"; do
        key="${line%%|*}"
        new_key="${line#*|}"
        rewrite_pairs+=("${key}=${new_key}")
    done
    if [[ ${#rewrite_pairs[@]} -gt 0 ]]; then
        RewriteComposeEnvKeys "$compose_file" "${rewrite_pairs[@]}"
        if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
            for line in "${env_rename[@]}"; do
                key="${line%%|*}"
                new_key="${line#*|}"
                RewriteEnvKeyInFile "$envFile" "$key" "$new_key"
            done
        fi
        while IFS= read -r ef; do
            [[ -n "$ef" ]] || continue
            for line in "${env_rename[@]}"; do
                key="${line%%|*}"
                new_key="${line#*|}"
                RewriteEnvKeyInFile "$ef" "$key" "$new_key"
            done
        done < <(ServiceEnvFiles "$compose_file")
    fi

    Say ok "Renamed $old → $new."
    if [[ "$loc" == "archive" ]]; then
        Say info "Still archived. dc unarchive $new"
    else
        Say info "Disabled. dc enable $new"
        Say next "dc up $new"
    fi
}

ComposeLineStatus() {
    local line="$1"
    local status
    line="${line//$'\r'/}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && return 1
    if [[ "$line" =~ ^\[[^]]+\][[:space:]]+[A-Za-z]+[[:space:]]+[0-9]+/[0-9]+[[:space:]]*$ ]]; then
        return 1
    fi
    if [[ "$line" =~ Resource[[:space:]]+is[[:space:]]+still[[:space:]]+in[[:space:]]+use ]]; then
        printf '%s' "InUse"
        return 0
    fi
    if [[ "$line" =~ [[:space:]][0-9]+([.][0-9]+)?s[[:space:]]*$ ]]; then
        line="${line% *}"
        line="${line%"${line##*[![:space:]]}"}"
    fi
    if [[ ! "$line" =~ (Container|Network|Volume|Image)[[:space:]] ]]; then
        return 2
    fi
    status="${line##* }"
    if [[ ! "$status" =~ ^[A-Za-z]+$ ]]; then
        return 2
    fi
    printf '%s' "$status"
    return 0
}

ComposeStatusAllowed() {
    local verb="$1"
    local status="$2"
    local ok=""
    case "$verb" in
        up|start|unpause) ok=" Running Healthy " ;;
        restart) ok=" Started Running Healthy " ;;
        stop) ok=" Stopped " ;;
        pause) ok=" Paused " ;;
        down) ok=" Removed InUse " ;;
        *) return 1 ;;
    esac
    [[ "$ok" == *" $status "* ]]
}

ComposeOutputSteady() {
    local verb="$1"
    local file="$2"
    local line status code count=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        code=0
        status="$(ComposeLineStatus "$line")" || code=$?
        if [[ "$code" -eq 1 ]]; then
            continue
        fi
        if [[ "$code" -ne 0 ]]; then
            return 1
        fi
        ComposeStatusAllowed "$verb" "$status" || return 1
        if [[ "$status" != "InUse" ]]; then
            count=$((count+1))
        fi
    done < <(tr '\r' '\n' < "$file")
    [[ "$count" -gt 0 ]]
}

ComposeSteadyLabel() {
    local verb="$1"
    local file="$2"
    local line status code key n
    local -A tally=()
    local order=(running healthy restarted started stopped paused removed)
    while IFS= read -r line || [[ -n "$line" ]]; do
        code=0
        status="$(ComposeLineStatus "$line")" || code=$?
        [[ "$code" -eq 0 ]] || continue
        [[ "$status" == "InUse" ]] && continue
        if [[ "$verb" == "restart" && "$status" == "Started" ]]; then
            key="restarted"
        else
            key="${status,,}"
        fi
        tally["$key"]=$((${tally[$key]:-0}+1))
    done < <(tr '\r' '\n' < "$file")
    local joined=""
    for key in "${order[@]}"; do
        n="${tally[$key]:-0}"
        [[ "$n" -gt 0 ]] || continue
        if [[ -z "$joined" ]]; then
            joined="$n $key"
        else
            joined="$joined, $n $key"
        fi
    done
    if [[ -z "$joined" ]]; then
        printf '%s' "done"
        return 0
    fi
    printf '%s' "$joined"
}

EnvFilesInDir() {
    local dir="$1"
    local f had_null=0
    local -a candidates=() found=()
    local -A seen=()

    [[ -d "$dir" ]] || return 0
    shopt -q nullglob && had_null=1
    shopt -s nullglob
    candidates=("$dir"/.env "$dir"/.env.* "$dir"/*.env)
    [[ "$had_null" -eq 1 ]] || shopt -u nullglob
    for f in "${candidates[@]}"; do
        [[ -f "$f" ]] || continue
        case "$f" in
            *.bak|*.example|*.sample|*.swp|*~) continue ;;
        esac
        if [[ -n "${envFile:-}" && "$f" -ef "$envFile" ]]; then
            continue
        fi
        [[ -n "${seen[$f]+x}" ]] && continue
        seen["$f"]=1
        found+=("$f")
    done
    if [[ ${#found[@]} -eq 0 ]]; then
        return 0
    fi
    printf '%s\n' "${found[@]}" | LC_ALL=C sort -u
}

ServiceEnvFiles() {
    EnvFilesInDir "$(dirname "$1")"
}

AllEnvFiles() {
    local dir f
    local -A seen=()
    if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
        printf '%s\n' "$envFile"
        seen["$envFile"]=1
    fi
    while IFS= read -r dir; do
        [[ -n "$dir" ]] || continue
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            [[ -n "${seen[$f]+x}" ]] && continue
            if [[ -n "${envFile:-}" && "$f" -ef "$envFile" ]]; then
                continue
            fi
            seen["$f"]=1
            printf '%s\n' "$f"
        done < <(EnvFilesInDir "$dir")
    done < <(ServiceDirs)
}

AppendEnvFileArgs() {
    local -n _env_args=$1
    local compose_file="$2"
    local f
    _env_args+=(--env-file "$envFile")
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        _env_args+=(--env-file "$f")
    done < <(ServiceEnvFiles "$compose_file")
}

RunOneCompose() {
    local file="$1"
    shift
    local -a args=(--file "$file")
    CheckDockerCompose
    AppendEnvFileArgs args "$file"
    "${DockerCmd[@]}" "${args[@]}" "$@"
}

Cmd() {
    local name resolved root compose_file part first=1
    local -a args=() run=()

    name="${folder:-}"
    if ! ValidServiceName "$name"; then
        Say baderr "cmd needs a service name."
        Say baderr "dc cmd plex"
        exit 1
    fi
    if ! resolved="$(ResolveServiceRoot "$name")"; then
        Say baderr "Service does not exist."
        exit 1
    fi
    root="${resolved%%|*}"
    if ! compose_file="$(ServiceComposeFile "$root")"; then
        Say baderr "Service does not exist."
        exit 1
    fi

    args=(--file "$compose_file")
    AppendEnvFileArgs args "$compose_file"
    if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
        run=("${EXTRA_ARGS[@]}")
    else
        run=(up -d)
    fi

    for part in "${DockerCmd[@]}" "${args[@]}" "${run[@]}"; do
        if [[ "$first" -eq 1 ]]; then
            printf '%q' "$part"
            first=0
        else
            printf ' %q' "$part"
        fi
    done
    printf '\n'
}

# Sets CHANGE_LABEL to what a compose run did, from its output file: a count of
# each finished state ("1 recreated, 1 started, 2 running"). Sets CHANGE_OTHER
# to 1 when the output also holds lines that are not resource states, such as
# a warning, so the caller can show them.
ComposeChangeLabel() {
    local file="$1" line status code key n
    local -A tally=()
    local -a order=()
    CHANGE_LABEL="" CHANGE_OTHER=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        code=0
        status="$(ComposeLineStatus "$line")" || code=$?
        if [[ "$code" -eq 2 ]]; then
            CHANGE_OTHER=1
            continue
        fi
        [[ "$code" -eq 0 && "$status" != "InUse" ]] || continue
        key="${status,,}"
        # Steps on the way to a state (Creating, Recreate, Waiting) are not counted.
        case "$key" in
            creating|recreating|starting|stopping|removing|restarting|pulling|building|waiting|killing|pausing|unpausing) continue ;;
            create|recreate|start|stop|remove|restart|pull|build|kill|pause|unpause|wait) continue ;;
        esac
        [[ -n "${tally[$key]+x}" ]] || order+=("$key")
        tally["$key"]=$((${tally[$key]:-0} + 1))
    done < <(tr '\r' '\n' < "$file")
    for key in "${order[@]}"; do
        n="${tally[$key]}"
        CHANGE_LABEL+="${CHANGE_LABEL:+, }$n $key"
    done
    [[ -n "$CHANGE_LABEL" ]] || CHANGE_LABEL="done"
}

# Sets ERROR_LINE to the last line of output file $1, shortened from the left
# to fit $2 columns: "Error response from daemon: …: Bind for 0.0.0.0:53 failed"
# keeps the end, which names the cause.
LastErrorLine() {
    local file="$1" max="$2" line last=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -n "$line" ]] && last="$line"
    done < <(tr '\r' '\n' < "$file")
    while (( ${#last} > max )) && [[ "$last" == *": "* ]]; do
        last="${last#*: }"
    done
    ERROR_LINE="${last:-failed}"
}

# Runs one compose command for a service in a batch and prints its row in the
# live table: unchanged, changed (with what changed), or failed (with the last
# error line). Output that needs reading in full is kept in BATCH_NOTE_* and
# printed under the table by RunServices. Sets BRIEF_KIND.
RunComposeBrief() {
    local index="$1"
    local total="$2"
    local name="$3"
    local file="$4"
    shift 4
    local verb="${1:-}"
    local outfile pid start status=0 spin='|/-\' tick=0
    local label last cols

    BRIEF_KIND=changed
    outfile="$(mktemp)" || {
        RunOneCompose "$file" "$@"
        return
    }
    RunOneCompose "$file" "$@" >"$outfile" 2>&1 &
    pid=$!
    start=$SECONDS
    while kill -0 "$pid" 2>/dev/null; do
        if [[ -t 1 ]]; then
            tick=$((tick + 1))
            # Every half second, show the newest line of output beside the spinner.
            if (( tick % 10 == 1 )); then
                last="$(tr '\r' '\n' < "$outfile" 2>/dev/null | tail -n 1)"
                last="${last#"${last%%[![:space:]]*}"}"
                TermWidth
                cols=$((TERM_COLS - ${#name} - 24))
                (( cols < 0 )) && cols=0
                last="${last:0:cols}"
            fi
            ElapsedText $((SECONDS - start))
            printf "\r\033[K  %b%s%b  %d/%d  %s  %b%s  %s%b" "$c_teal" "${spin:tick%4:1}" "$c_reset" \
                "$index" "$total" "$name" "$c_dim" "$ELAPSED_TEXT" "$last" "$c_reset"
        fi
        sleep 0.05
    done
    [[ -t 1 ]] && printf "\r\033[K"
    wait "$pid" || status=$?
    if [[ "$status" -ne 0 ]]; then
        BRIEF_KIND=failed
        LastErrorLine "$outfile" "${TBL_W[3]}"
        TableLiveRow "$index/$total" "${e_red}✘${e_reset} $name" "${e_red}failed${e_reset}" "${e_red}${ERROR_LINE}${e_reset}"
        BATCH_NOTE_NAME+=("$name")
        BATCH_NOTE_KIND+=(failed)
        BATCH_NOTE_TEXT+=("$(tr '\r' '\n' < "$outfile")")
        rm -f "$outfile"
        return "$status"
    fi
    if ComposeOutputSteady "$verb" "$outfile"; then
        BRIEF_KIND=steady
        label="$(ComposeSteadyLabel "$verb" "$outfile")"
        TableLiveRow "$index/$total" "${e_green}✔${e_reset} $name" "${e_dim}unchanged${e_reset}" "${e_dim}${label}${e_reset}"
        rm -f "$outfile"
        return 0
    fi
    BRIEF_KIND=changed
    ComposeChangeLabel "$outfile"
    if [[ "$CHANGE_OTHER" -eq 1 ]]; then
        CHANGE_LABEL+=" ${e_dim}· output below${e_reset}"
        BATCH_NOTE_NAME+=("$name")
        BATCH_NOTE_KIND+=(changed)
        BATCH_NOTE_TEXT+=("$(tr '\r' '\n' < "$outfile")")
    fi
    TableLiveRow "$index/$total" "${e_yellow}↑${e_reset} $name" "${e_yellow}changed${e_reset}" "$CHANGE_LABEL"
    rm -f "$outfile"
    return 0
}

RunServices() {
    local service="$1"
    shift
    local verb="${1:-}"
    local pretty=0
    local dir path failed=0 ran=0 answer
    local -a names=()
    local index=0 unchanged=0 changed=0 name_width=7 count_width detail_width i foot began
    case "$verb" in
        up|start|stop|restart|pause|unpause|down) pretty=1 ;;
    esac

    if [[ -z "$service" || "$service" == "all" ]]; then
        if [[ -z "$service" ]]; then
            case "$verb" in
                down|stop|restart)
                    answer="$(Ask "No service was provided. $verb every service? [y/N]")"
                    if [[ "$answer" != [yY] ]]; then
                        Say info "Exiting."
                        return
                    fi
                    ;;
                *)
                    answer="$(Ask "No service was provided. Loop through all services? [Y/n]")"
                    if [[ -n "$answer" && "$answer" != [yY] ]]; then
                        Say info "Exiting."
                        return
                    fi
                    ;;
            esac
        fi
        while IFS= read -r dir; do
            [[ -f "${dir}${COMPOSE_FILE}" ]] || continue
            names+=("$(basename "$dir")")
        done < <(ServiceDirs)
        if [[ ${#names[@]} -eq 0 ]]; then
            Say warn "No enabled services found."
            return
        fi
        if [[ "$pretty" -eq 1 ]]; then
            # The table is printed a row at a time, so its widths are set here.
            # Detail takes what the terminal has left, up to 60 columns.
            name_width="$(ColumnWidth 5 "${names[@]}")"
            name_width=$((name_width + 2))
            i=${#names[@]}
            count_width=$((2 * ${#i} + 1))
            TermWidth
            detail_width=60
            if (( TERM_COLS > 0 )); then
                detail_width=$((TERM_COLS - count_width - name_width - 9 - 15))
                (( detail_width > 60 )) && detail_width=60
                (( detail_width < 16 )) && detail_width=16
            fi
            BATCH_NOTE_NAME=() BATCH_NOTE_KIND=() BATCH_NOTE_TEXT=()
            began=$SECONDS
            printf "\n"
            TableLiveOpen "llll" "$count_width" "$name_width" 9 "$detail_width" -- "#" "Service" "Result" "Detail"
        fi
        for path in "${names[@]}"; do
            index=$((index+1))
            ran=1
            if [[ "$pretty" -eq 1 ]]; then
                if RunComposeBrief "$index" "${#names[@]}" "$path" "$APPS/$path/$COMPOSE_FILE" "$@"; then
                    if [[ "$BRIEF_KIND" == "steady" ]]; then
                        unchanged=$((unchanged+1))
                    else
                        changed=$((changed+1))
                    fi
                else
                    failed=$((failed+1))
                fi
            else
                printf "%b── %s ──%b\n" "$c_blue" "$path" "$c_reset"
                if ! RunOneCompose "$APPS/$path/$COMPOSE_FILE" "$@"; then
                    failed=$((failed+1))
                fi
            fi
        done
        if [[ "$pretty" -eq 1 && "$ran" -eq 1 ]]; then
            TableLiveClose
            for i in "${!BATCH_NOTE_NAME[@]}"; do
                if [[ "${BATCH_NOTE_KIND[$i]}" == failed ]]; then
                    printf "  %b── %s ──%b\n" "$c_red" "${BATCH_NOTE_NAME[$i]}" "$c_reset"
                else
                    printf "  %b── %s ──%b\n" "$c_yellow" "${BATCH_NOTE_NAME[$i]}" "$c_reset"
                fi
                printf '%s\n' "${BATCH_NOTE_TEXT[$i]}"
            done
            ElapsedText $((SECONDS - began))
            foot="${unchanged} unchanged · "
            if [[ "$changed" -gt 0 ]]; then
                foot+="${e_yellow}${changed} changed${e_reset} · "
            else
                foot+="0 changed · "
            fi
            if [[ "$failed" -gt 0 ]]; then
                foot+="${e_red}${failed} failed${e_reset}"
            else
                foot+="0 failed"
            fi
            Foot "$foot ${e_dim}· ${ELAPSED_TEXT}${e_reset}"
        fi
        [[ "$failed" -eq 0 ]] || exit 1
        return
    fi

    if [[ "$service" == *"/"* || "$service" == *".."* || "$service" == "." ]]; then
        Say bad "Invalid service name."
        exit 1
    fi
    if [[ -f "$APPS/$service/$COMPOSE_FILE" ]]; then
        ConfirmNamedApps "$APPS/$service/$COMPOSE_FILE" "$service" "$@"
        printf "%b── %s ──%b\n" "$c_blue" "$service" "$c_reset"
        RunOneCompose "$APPS/$service/$COMPOSE_FILE" "$@" || exit 1
        return
    fi
    if [[ -f "$APPS/$service/$COMPOSE_FILE_DISABLED" ]]; then
        Say warn "Service is disabled."
        case "$verb" in
            up|start|restart|build)
                answer="$(Ask "Enable $service and $verb? [y/N]")"
                if [[ "$answer" != [yY] ]]; then
                    Say info "Left $service disabled."
                    exit 1
                fi
                mv -- "$APPS/$service/$COMPOSE_FILE_DISABLED" "$APPS/$service/$COMPOSE_FILE" || {
                    Say bad "Could not enable $service."
                    exit 1
                }
                Say ok "Enabled $service."
                ConfirmNamedApps "$APPS/$service/$COMPOSE_FILE" "$service" "$@"
                printf "%b── %s ──%b\n" "$c_blue" "$service" "$c_reset"
                RunOneCompose "$APPS/$service/$COMPOSE_FILE" "$@" || exit 1
                return
                ;;
            *)
                Say next "dc enable $service"
                exit 1
                ;;
        esac
    fi
    Say bad "Service does not exist."
    exit 1
}

JoinRecords() {
    local sep="$1"
    local line="" extra="" count=0
    while true; do
        line=""
        IFS= read -r line || [[ -n "$line" ]] || break
        count=0
        extra="$line"
        while [[ "$extra" == *"$sep"* ]]; do
            extra="${extra#*"$sep"}"
            count=$((count + 1))
        done
        while [[ "$count" -lt 3 ]]; do
            extra=""
            IFS= read -r extra || [[ -n "$extra" ]] || break
            line+=" $extra"
            while [[ "$extra" == *"$sep"* ]]; do
                extra="${extra#*"$sep"}"
                count=$((count + 1))
            done
        done
        printf '%s\n' "$line"
    done
}

LoadContainers() {
    local cname cstatus cports project service
    local -a raw=() ordered=()
    local sep=$'\x1e' line
    local fmt="{{.Names}}${sep}{{.Status}}${sep}{{.Ports}}${sep}{{.Label \"com.docker.compose.project\"}}"
    local want=""

    CTR_SVC=()
    CTR_NAME=()
    CTR_STATUS=()
    CTR_PORTS=()
    if [[ -n "${folder:-}" && "$folder" != "all" ]]; then
        want="${folder,,}"
    fi
    if ! docker ps -a --format "$fmt" >/dev/null 2>&1; then
        Say bad "docker ps failed."
        return 1
    fi
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        raw+=("$line")
    done < <(docker ps -a --format "$fmt" | JoinRecords "$sep")

    for line in "${raw[@]}"; do
        IFS=$sep read -r cname cstatus cports project <<< "$line"
        [[ -z "$cname" ]] && continue
        service="${project:-"-"}"
        if [[ -n "$want" && "${service,,}" != "$want" ]]; then
            continue
        fi
        ordered+=("${service}${sep}${cname}${sep}${cstatus}${sep}$(ShortenPorts "$cports")")
    done
    if [[ ${#ordered[@]} -eq 0 ]]; then
        return 0
    fi
    while IFS=$sep read -r service cname cstatus cports; do
        [[ -z "$cname" ]] && continue
        CTR_SVC+=("$service")
        CTR_NAME+=("$cname")
        CTR_STATUS+=("$cstatus")
        CTR_PORTS+=("$cports")
    done < <(printf '%s\n' "${ordered[@]}" | sort -t "$sep" -k1,1 -k2,2)
}

OneLine() {
    local s="$1"
    s="${s//$'\r'/ }"
    s="${s//$'\n'/ }"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    while [[ "$s" == *"  "* ]]; do
        s="${s//  / }"
    done
    if (( ${#s} > 160 )); then
        s="${s:0:157}..."
    fi
    printf '%s' "$s"
}

CleanError() {
    local s="$1"
    [[ -z "$s" || "$s" == '""' || "$s" == "null" ]] && return 0
    s="${s#\"}"
    s="${s%\"}"
    s="${s//\\n/ }"
    s="${s//\\r/ }"
    s="${s//\\\"/}"
    s="${s//\\\\/\\}"
    OneLine "$s"
}

ClassifyStatus() {
    local low
    low="${1,,}"
    case "$low" in
        *restarting*) printf '%s' restarting ;;
        *dead*) printf '%s' dead ;;
        *unhealthy*) printf '%s' unhealthy ;;
        created*) printf '%s' created ;;
        exited\ \(0\)*|exited\ \(143\)*) ;;
        exited\ *) printf '%s' exited ;;
    esac
}

KeepIssue() {
    local kind="$1" oom="$2" restarts="$3" code="$4"
    [[ -n "$kind" ]] || return 1
    if [[ "$kind" == "exited" && "$code" == "137" && "$oom" != "true" ]]; then
        if [[ ! "$restarts" =~ ^[0-9]+$ || "$restarts" -eq 0 ]]; then
            return 1
        fi
    fi
    return 0
}

IssueHint() {
    local kind="$1" oom="$2" restarts="$3" code="$4" error="$5" policy="$6"
    local hint=""
    case "$kind" in
        unhealthy)
            hint="Health check is failing."
            ;;
        restarting)
            if [[ "$oom" == "true" ]]; then
                hint="Restarting because it ran out of memory."
            elif [[ "$restarts" =~ ^[0-9]+$ && "$restarts" -gt 1 && "$code" =~ ^[0-9]+$ ]]; then
                hint="Restarting after exit ${code}. Docker has restarted it ${restarts} times."
            elif [[ "$restarts" =~ ^[0-9]+$ && "$restarts" -gt 1 ]]; then
                hint="Restarting. Docker has restarted it ${restarts} times."
            elif [[ "$code" =~ ^[0-9]+$ ]]; then
                hint="Restarting after exit ${code}."
            else
                hint="Restarting."
            fi
            ;;
        exited)
            if [[ "$oom" == "true" ]]; then
                hint="It ran out of memory."
            elif [[ "$policy" == "on-failure" && "$restarts" =~ ^[0-9]+$ && "$restarts" -gt 0 ]]; then
                hint="Docker stopped trying after ${restarts} restarts."
            elif [[ "$code" == "137" && "$restarts" =~ ^[0-9]+$ && "$restarts" -gt 0 ]]; then
                hint="It was killed (exit 137) after ${restarts} restarts."
            elif [[ "$code" == "137" ]]; then
                hint="It was killed (exit 137)."
            elif [[ "$code" =~ ^[0-9]+$ && "$restarts" =~ ^[0-9]+$ && "$restarts" -gt 1 ]]; then
                hint="It exited with code ${code} after ${restarts} restarts."
            elif [[ "$code" =~ ^[0-9]+$ ]]; then
                hint="It exited with code ${code}."
            else
                hint="It exited with a failure code."
            fi
            ;;
        dead)
            hint="Docker marked this container dead."
            ;;
        created)
            hint="Created and never started."
            ;;
    esac
    if [[ -n "$error" ]]; then
        hint="${hint} ${error}"
    fi
    printf '%s' "$hint"
}

IssueCommands() {
    local kind="$1" service="$2" cname="$3"
    local who logs_cmd start_cmd
    if [[ -z "$service" || "$service" == "-" ]]; then
        who="$(printf '%q' "$cname")"
        logs_cmd="docker logs ${who} --tail 80"
        start_cmd="docker start ${who}"
        case "$kind" in
            unhealthy|restarting) printf '%s\n' "$logs_cmd" ;;
            exited) printf '%s\n' "$logs_cmd" "$start_cmd" ;;
            dead) printf '%s\n' "docker rm -f ${who}" ;;
            created) printf '%s\n' "$start_cmd" ;;
        esac
        return 0
    fi
    who="$(printf '%q' "$service")"
    logs_cmd="dc logs ${who} -- --tail 80"
    start_cmd="dc start ${who}"
    case "$kind" in
        unhealthy|restarting) printf '%s\n' "$logs_cmd" ;;
        exited) printf '%s\n' "$logs_cmd" "$start_cmd" ;;
        dead) printf '%s\n' "dc up ${who}" ;;
        created) printf '%s\n' "$start_cmd" ;;
    esac
}

ReadInspect() {
    local name="$1"
    local sep=$'\x1e'
    local fmt="{{.State.OOMKilled}}${sep}{{.RestartCount}}${sep}{{.State.ExitCode}}${sep}{{json .State.Error}}${sep}{{.HostConfig.RestartPolicy.Name}}"
    docker inspect --format "$fmt" "$name" 2>/dev/null || true
}

LastHealthLine() {
    local name="$1"
    local sep=$'\x1e' blob="" part="" last=""
    local fmt="{{if .State.Health}}{{range .State.Health.Log}}{{.Output}}${sep}{{end}}{{end}}"
    blob="$(docker inspect --format "$fmt" "$name" 2>/dev/null || true)"
    [[ -n "$blob" ]] || return 0
    while [[ "$blob" == *"$sep"* ]]; do
        part="${blob%%"$sep"*}"
        blob="${blob#*"$sep"}"
        [[ -n "${part//[[:space:]]/}" ]] && last="$part"
    done
    [[ -n "${blob//[[:space:]]/}" ]] && last="$blob"
    [[ -n "$last" ]] || return 0
    OneLine "$last"
}

# Sets LOG_TAIL to the last six non-empty log lines of container $1.
LogTail() {
    local name="$1"
    local -a kept=()
    local line i start
    LOG_TAIL=()
    while IFS= read -r line; do
        line="${line//$'\r'/}"
        line="$(printf '%s' "$line" | sed -E $'s/\x1B\\[[0-9;]*[[:alpha:]]//g')"
        [[ -z "${line//[[:space:]]/}" ]] && continue
        if (( ${#line} > 140 )); then
            line="${line:0:137}..."
        fi
        kept+=("$line")
    done < <(docker logs --tail 30 "$name" 2>&1 || true)
    [[ ${#kept[@]} -eq 0 ]] && return 0
    start=0
    if (( ${#kept[@]} > 6 )); then
        start=$(( ${#kept[@]} - 6 ))
    fi
    for (( i=start; i<${#kept[@]}; i++ )); do
        LOG_TAIL+=("${kept[$i]}")
    done
}

ShortenPorts() {
    local raw="$1"
    local part left right short seen=" " out=""
    local -a parts=()
    [[ -z "$raw" ]] && return 0
    IFS=',' read -r -a parts <<< "$raw"
    for part in "${parts[@]}"; do
        part="${part#"${part%%[![:space:]]*}"}"
        part="${part%"${part##*[![:space:]]}"}"
        [[ -z "$part" || "$part" == \[* ]] && continue
        part="${part%/*}"
        if [[ "$part" == *'->'* ]]; then
            left="${part%%->*}"
            right="${part#*->}"
            left="${left##*:}"
            if [[ "$left" == "$right" ]]; then
                short="$left"
            else
                short="${left}→${right}"
            fi
        else
            short="${part##*:}"
        fi
        [[ -z "$short" || "$seen" == *" $short "* ]] && continue
        seen+="$short "
        if [[ -n "$out" ]]; then
            out+="  $short"
        else
            out="$short"
        fi
    done
    printf '%s' "$out"
}

# Splits a docker ps status into CTR_STATE ("healthy", "exited (1)"), CTR_AGE
# ("2d", "14s ago"), CTR_MARK, and CTR_COLOR, so the state can be read down a column.
ContainerState() {
    local status="$1" low age="" n unit
    low="${status,,}"
    CTR_STATE="$low" CTR_AGE="-" CTR_MARK="!" CTR_COLOR="$e_yellow"
    case "$low" in
        up\ *)
            age="${status#* }"
            CTR_STATE="running" CTR_MARK="✔" CTR_COLOR="$e_green"
            if [[ "$age" == *" ("*")" ]]; then
                CTR_STATE="${age##* (}"
                CTR_STATE="${CTR_STATE%)}"
                CTR_STATE="${CTR_STATE,,}"
                age="${age% (*}"
            fi
            case "$CTR_STATE" in
                healthy|running) ;;
                paused) CTR_MARK="!" CTR_COLOR="$e_yellow" ;;
                health:\ starting) CTR_STATE="starting" CTR_MARK="!" CTR_COLOR="$e_yellow" ;;
                *) CTR_MARK="!" CTR_COLOR="$e_yellow" ;;
            esac
            ;;
        restarting*)
            CTR_STATE="restarting"
            age="${status#*) }"
            ;;
        exited*|dead*)
            CTR_STATE="${low%%)*}"
            [[ "$low" == *")"* ]] && CTR_STATE+=")"
            CTR_MARK="✘" CTR_COLOR="$e_red"
            age="${status#*) }"
            [[ "$age" == "$status" ]] && age=""
            ;;
        created*)
            CTR_STATE="created"
            ;;
        *) return 0 ;;
    esac
    # "2 days", "About an hour", "Less than a second", "14 seconds ago"
    [[ -n "$age" ]] || return 0
    low="${age,,}"
    low="${low/about an /1 }"
    low="${low/about a /1 }"
    low="${low/less than a second/1 second}"
    if [[ "$low" =~ ^([0-9]+)\ ([a-z]+)(\ ago)?$ ]]; then
        n="${BASH_REMATCH[1]}"
        unit="${BASH_REMATCH[2]}"
        case "$unit" in
            second*) unit=s ;;
            minute*) unit=m ;;
            hour*) unit=h ;;
            day*) unit=d ;;
            week*) unit=w ;;
            month*) unit=mo ;;
            year*) unit=y ;;
        esac
        CTR_AGE="${n}${unit}${BASH_REMATCH[3]}"
    else
        CTR_AGE="$age"
    fi
}

Ps() {
    local i ports_text service prev="" running=0 trouble=0 stopped=0 foot
    local want="" have_dir=0
    local -a order=()

    if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
        Banner "ps"
        RunServices "$folder" ps "${EXTRA_ARGS[@]}"
        return
    fi
    if [[ -n "$folder" && "$folder" != "all" ]]; then
        want="${folder,,}"
        [[ -d "$APPS/$folder" ]] && have_dir=1
    fi
    LoadContainers || return 1
    if [[ ${#CTR_NAME[@]} -eq 0 ]]; then
        if [[ -n "$want" && "$have_dir" -eq 0 ]]; then
            Say bad "Service does not exist."
            exit 1
        fi
        Say info "No containers."
        return 0
    fi
    # Containers that no compose project started sort first; show them last.
    for i in "${!CTR_NAME[@]}"; do
        [[ "${CTR_SVC[$i]}" != "-" ]] && order+=("$i")
    done
    for i in "${!CTR_NAME[@]}"; do
        [[ "${CTR_SVC[$i]}" == "-" ]] && order+=("$i")
    done
    printf "\n"
    TableNew "lllrl" "Service" "Container" "State" "Uptime" "Ports"
    for i in "${order[@]}"; do
        ContainerState "${CTR_STATUS[$i]}"
        case "$CTR_MARK" in
            "✔") running=$((running + 1)) ;;
            "✘") stopped=$((stopped + 1)) ;;
            *) trouble=$((trouble + 1)) ;;
        esac
        ports_text="${CTR_PORTS[$i]}"
        [[ -z "$ports_text" ]] && ports_text="${e_dim}-${e_reset}"
        # The service name is shown once per group of containers.
        service="${CTR_SVC[$i]}"
        if [[ "$service" == "$prev" ]]; then
            service=""
        else
            prev="$service"
            [[ "$service" == "-" ]] && service="${e_dim}(not dc)${e_reset}"
        fi
        TableRow "$service" "${CTR_COLOR}${CTR_MARK}${e_reset} ${CTR_NAME[$i]}" \
            "${CTR_COLOR}${CTR_STATE}${e_reset}" "$CTR_AGE" "$ports_text"
    done
    TableEnd
    foot="${#CTR_NAME[@]} containers · ${e_green}${running} running${e_reset}"
    [[ "$trouble" -gt 0 ]] && foot+=" · ${e_yellow}${trouble} unhealthy or restarting${e_reset}"
    [[ "$stopped" -gt 0 ]] && foot+=" · ${e_red}${stopped} exited${e_reset}"
    if (( trouble + stopped > 0 )); then
        NextCmd "dc issue"
        foot+="    $NEXT_TEXT"
    fi
    Foot "$foot"
}

Issue() {
    local want="" have_dir=0
    local i kind hint health cmd service prev="" line width
    local oom restarts code error policy blob low
    local sep=$'\x1e'
    local problems=0
    local -a p_title=() p_health=() p_logs=() cmds=() lines=()
    local -A seen_cmd=()

    if [[ -n "$folder" && "$folder" != "all" ]]; then
        want="${folder,,}"
        [[ -d "$APPS/$folder" ]] && have_dir=1
    fi
    LoadContainers || return 1
    if [[ ${#CTR_NAME[@]} -eq 0 && -n "$want" && "$have_dir" -eq 0 ]]; then
        Say bad "Service does not exist."
        exit 1
    fi

    TableNew "llll" "Service" "Container" "State" "Why"
    for i in "${!CTR_NAME[@]}"; do
        kind="$(ClassifyStatus "${CTR_STATUS[$i]}")"
        [[ -n "$kind" ]] || continue
        low="${CTR_STATUS[$i],,}"
        oom="" restarts="" code="" error="" policy=""
        blob="$(ReadInspect "${CTR_NAME[$i]}")"
        if [[ -n "$blob" ]]; then
            IFS=$sep read -r oom restarts code error policy <<< "$blob"
            error="$(CleanError "$error")"
        fi
        if [[ "$kind" == "restarting" || "$kind" == "exited" ]]; then
            if [[ ! "$code" =~ ^[0-9]+$ && "$low" =~ \(([0-9]+)\) ]]; then
                code="${BASH_REMATCH[1]}"
            fi
        fi
        KeepIssue "$kind" "$oom" "$restarts" "$code" || continue

        problems=$((problems + 1))
        hint="$(IssueHint "$kind" "$oom" "$restarts" "$code" "$error" "$policy")"
        health=""
        [[ "$kind" == "unhealthy" ]] && health="$(LastHealthLine "${CTR_NAME[$i]}")"
        ContainerState "${CTR_STATUS[$i]}"
        [[ "$CTR_AGE" == *ago ]] && hint+=" ${e_dim}· ${CTR_AGE}${e_reset}"
        # The service name is shown once per group of containers.
        service="${CTR_SVC[$i]}"
        if [[ "$service" == "$prev" ]]; then
            service=""
        else
            prev="$service"
            [[ "$service" == "-" ]] && service="${e_dim}(not dc)${e_reset}"
        fi
        TableRow "$service" "${CTR_COLOR}${CTR_MARK}${e_reset} ${CTR_NAME[$i]}" \
            "${CTR_COLOR}${CTR_STATE}${e_reset}" "$hint"
        while IFS= read -r cmd; do
            [[ -z "$cmd" || -n "${seen_cmd[$cmd]+x}" ]] && continue
            seen_cmd["$cmd"]=1
            cmds+=("$cmd")
        done < <(IssueCommands "$kind" "${CTR_SVC[$i]}" "${CTR_NAME[$i]}")
        LOG_TAIL=()
        [[ "$kind" != "created" ]] && LogTail "${CTR_NAME[$i]}"
        p_title+=("${CTR_COLOR}${CTR_MARK}${e_reset} ${e_bold}${CTR_NAME[$i]}${e_reset}")
        p_health+=("$health")
        p_logs+=("$(printf '%s\n' "${LOG_TAIL[@]}")")
    done

    if [[ "$problems" -eq 0 ]]; then
        Say ok "No issues."
        return 0
    fi
    printf "\n"
    TableEnd
    # Panels are at least as wide as the table above them.
    width=$((3 * TBL_N - 3))
    for i in "${TBL_W[@]}"; do
        width=$((width + i))
    done
    PANEL_MIN="$width"
    for i in "${!p_title[@]}"; do
        lines=()
        [[ -n "${p_health[$i]}" ]] && lines+=("${p_health[$i]}")
        while IFS= read -r line; do
            [[ -n "$line" ]] && lines+=("${e_dim}${line}${e_reset}")
        done <<< "${p_logs[$i]}"
        [[ ${#lines[@]} -gt 0 ]] || continue
        if [[ -n "${p_health[$i]}" ]]; then
            Panel "$e_dim" "${p_title[$i]} ${e_dim}· health check, then last log lines${e_reset}" "${lines[@]}"
        else
            Panel "$e_dim" "${p_title[$i]} ${e_dim}· last log lines${e_reset}" "${lines[@]}"
        fi
    done
    PANEL_MIN=0
    Foot "${e_yellow}${problems} container(s) need attention${e_reset}"
    for cmd in "${cmds[@]}"; do
        NextCmd "$cmd"
        Foot "$NEXT_TEXT"
    done
}

# Reads "name<sep>cpu%<sep>used / limit<sep>mem%<sep>in / out" lines and prints
# the containers named in $2 (one per line) sorted by CPU, highest first, as
# cpu|used|mem%|in|out|name, then one "total|cpu|memory|mem%" line. Memory is
# summed in bytes and shown in MiB or GiB.
StatsRows() {
    STATS_KEEP="$2" awk -F "$1" '
        function bytes(v,    n, u) {
            n = v + 0
            u = v
            sub(/^[0-9.]+/, "", u)
            if (u == "kB") return n * 1000
            if (u == "MB") return n * 1000 * 1000
            if (u == "GB") return n * 1000 * 1000 * 1000
            if (u == "KiB") return n * 1024
            if (u == "MiB") return n * 1024 * 1024
            if (u == "GiB") return n * 1024 * 1024 * 1024
            if (u == "TiB") return n * 1024 * 1024 * 1024 * 1024
            return n
        }
        function spaced(v,    n, u) {
            n = v
            sub(/[A-Za-z]+$/, "", n)
            u = v
            sub(/^[0-9.]+/, "", u)
            return n " " u
        }
        BEGIN {
            wanted = split(ENVIRON["STATS_KEEP"], list, "\n")
            for (i = 1; i <= wanted; i++) keep[list[i]] = 1
        }
        NF >= 5 {
            name = $1
            sub(/^\//, "", name)
            if (!(name in keep)) next
            cpu = $2; sub(/%$/, "", cpu)
            memp = $4; sub(/%$/, "", memp)
            used = $3; sub(/ *\/.*$/, "", used)
            nin = $5; sub(/ *\/.*$/, "", nin)
            nout = $5; sub(/^.*\/ */, "", nout)
            rows[++count] = sprintf("%s|%s|%s|%s|%s|%s", cpu, spaced(used), memp, spaced(nin), spaced(nout), name)
            key[count] = cpu + 0
            tcpu += cpu; tmemp += memp; tmem += bytes(used)
        }
        END {
            for (i = 1; i <= count; i++) {
                best = i
                for (j = i + 1; j <= count; j++) if (key[j] > key[best]) best = j
                t = rows[i]; rows[i] = rows[best]; rows[best] = t
                k = key[i]; key[i] = key[best]; key[best] = k
                print rows[i]
            }
            if (tmem >= 1024 * 1024 * 1024) mem = sprintf("%.2f GiB", tmem / 1024 / 1024 / 1024)
            else mem = sprintf("%.1f MiB", tmem / 1024 / 1024)
            printf "total|%.2f|%s|%.2f\n", tcpu, mem, tmemp
        }
    '
}

Stats() {
    local sep=$'\x1e' cpu mem memp nin nout name service i
    local -A svc_of=()
    local want="" have_dir=0
    local fmt="{{.Name}}${sep}{{.CPUPerc}}${sep}{{.MemUsage}}${sep}{{.MemPerc}}${sep}{{.NetIO}}"
    local stats_file count=0

    local -a running=()
    local low

    if [[ -n "$folder" && "$folder" != "all" ]]; then
        want="${folder,,}"
        [[ -d "$APPS/$folder" ]] && have_dir=1
    fi
    LoadContainers || return 1
    if [[ ${#CTR_NAME[@]} -eq 0 ]]; then
        if [[ -n "$want" && "$have_dir" -eq 0 ]]; then
            Say bad "Service does not exist."
            exit 1
        fi
        Say info "No containers."
        return 0
    fi
    for i in "${!CTR_NAME[@]}"; do
        low="${CTR_STATUS[$i],,}"
        [[ "$low" == up\ * ]] || continue
        running+=("${CTR_NAME[$i]}")
        svc_of["${CTR_NAME[$i]}"]="${CTR_SVC[$i]}"
    done
    if [[ ${#running[@]} -eq 0 ]]; then
        Say info "No running containers."
        return 0
    fi

    [[ -t 2 ]] && printf '\r\033[K  %b·%b  Sampling running containers.' "$c_teal" "$c_reset" >&2
    stats_file="$(mktemp)" || {
        Say bad "docker stats failed."
        return 1
    }
    if ! docker stats --no-stream --format "$fmt" "${running[@]}" >"$stats_file" 2>"$stats_file.err"; then
        [[ -t 2 ]] && printf '\r\033[K' >&2
        Say bad "docker stats failed."
        cat "$stats_file.err" >&2
        rm -f "$stats_file" "$stats_file.err"
        return 1
    fi
    [[ -t 2 ]] && printf '\r\033[K' >&2
    rm -f "$stats_file.err"

    TableNew "llrrrrr" "Service" "Container" "CPU %" "Memory" "Mem %" "Net in" "Net out"
    while IFS='|' read -r cpu mem memp nin nout name; do
        if [[ "$cpu" == total ]]; then
            [[ "$count" -gt 0 ]] || break
            TableRule
            TableRow "${e_bold}total${e_reset}" "${e_bold}${count} running${e_reset}" "${e_bold}${mem}${e_reset}" \
                "${e_bold}${memp}${e_reset}" "${e_bold}${nin}${e_reset}" "" ""
            continue
        fi
        [[ -n "$name" ]] || continue
        count=$((count + 1))
        service="${svc_of[$name]:--}"
        [[ "$service" == "-" ]] && service="${e_dim}(not dc)${e_reset}"
        # One busy container is the usual reason to look at this screen.
        [[ "${cpu%%.*}" =~ ^[0-9]+$ && "${cpu%%.*}" -ge 50 ]] && cpu="${e_yellow}${cpu}${e_reset}"
        TableRow "$service" "$name" "$cpu" "$mem" "$memp" "$nin" "$nout"
    done < <(StatsRows "$sep" "$(printf '%s\n' "${running[@]}")" < "$stats_file")
    rm -f "$stats_file"
    if [[ "$count" -eq 0 ]]; then
        Say info "No running containers."
        return 0
    fi
    printf "\n"
    TableEnd
    Foot "${e_dim}sorted by CPU${e_reset}"
}

Disk() {
    Banner "df"
    if ! docker system df; then
        Say bad "docker system df failed."
        return 1
    fi
}

# Clean [--yes]: options also come from EXTRA_ARGS.
Clean() {
    local arg yes=0 answer tried=0 did=0 prune_help
    local -a volume_cmd=(docker volume prune -f)
    for arg in "$@" "${EXTRA_ARGS[@]}"; do
        case "$arg" in
            --yes) yes=1 ;;
            *)
                Say bad "Clean takes an optional --yes."
                Say next "dc clean"
                Say next "dc clean --yes"
                exit 1
                ;;
        esac
    done
    Banner "clean"
    Say info "This cleans the whole Docker host."
    if ! docker system df; then
        Say bad "docker system df failed."
        return 1
    fi
    printf "\n"
    if [[ "$yes" -eq 0 ]] && NonInteractive; then
        Say info "Non-interactive: nothing removed without --yes."
        return 0
    fi
    # Docker 23+ prunes only anonymous volumes unless --all is passed.
    prune_help="$(docker volume prune --help 2>/dev/null)"
    [[ "$prune_help" == *--all* ]] && volume_cmd=(docker volume prune --all -f)

    if [[ "$yes" -eq 1 ]]; then
        answer=y
    else
        answer="$(Ask "Remove unused images, build cache, stopped containers, and networks? [y/N]")"
    fi
    if [[ "$answer" == [yY] ]]; then
        tried=1
        if docker system prune -a -f; then
            did=1
        else
            Say bad "System prune failed."
        fi
    fi
    if [[ "$yes" -eq 1 ]]; then
        answer=y
        Say warn "Removing every volume not attached to a container, named ones too."
    else
        answer="$(Ask "Remove every volume not attached to a container, named ones too? Their data is deleted. [y/N]")"
    fi
    if [[ "$answer" == [yY] ]]; then
        tried=1
        if "${volume_cmd[@]}"; then
            did=1
        else
            Say bad "Volume prune failed."
        fi
    fi
    if [[ "$tried" -eq 0 ]]; then
        Say info "Nothing removed."
        return 0
    fi
    if [[ "$did" -eq 1 ]]; then
        printf "\n"
        docker system df || true
    fi
}

Cp() {
    local file
    Banner "cp"
    if [[ -z "$folder" || "$folder" == "all" ]]; then
        Say bad "Copy needs a service name."
        Say next "dc cp plex -- ./file plex:/tmp/file"
        exit 1
    fi
    if [[ ${#EXTRA_ARGS[@]} -lt 2 ]]; then
        Say bad "Copy needs a source and a destination."
        Say next "dc cp $folder -- ./file $folder:/tmp/file"
        exit 1
    fi
    RequireComposeFile "$APPS/$folder"
    [[ "$SVC_ENABLED" -eq 1 ]] || Say warn "Service is disabled."
    RunOneCompose "$SVC_COMPOSE" cp "${EXTRA_ARGS[@]}"
}

ValidServiceName() {
    local name="$1"
    [[ -n "$name" && "$name" != "all" && "$name" != "." && "$name" != ".." ]] || return 1
    [[ "$name" != *"/"* && "$name" != *".."* && "$name" != *$'\n'* ]] || return 1
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]]
}

# Unique ${VAR} / $VAR names in compose text on stdin, one awk pass.
# Skips $$ (an escaped $) and full-line # comments.
ComposeVarNamesStdin() {
    awk '
        /^[[:space:]]*#/ { next }
        {
            s = $0
            gsub(/[$][$]/, "", s)
            while (match(s, /[$][{]?[A-Za-z_][A-Za-z0-9_]*/)) {
                n = substr(s, RSTART, RLENGTH)
                s = substr(s, RSTART + RLENGTH)
                sub(/^[$][{]?/, "", n)
                if (!(n in seen)) { seen[n] = 1; print n }
            }
        }
    '
}

# Unique ${VAR} / $VAR names in a compose file.
ComposeVarNames() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    ComposeVarNamesStdin < "$file"
}

declare -A ENV_MAP_SRC=() ENV_MAP_LINE=()

LoadEnvMapFile() {
    local file="$1" src="$2" line k
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
        k="${BASH_REMATCH[1]}"
        ENV_MAP_SRC["$k"]="$src"
        ENV_MAP_LINE["$k"]="${line#"${line%%[![:space:]]*}"}"
    done < "$file"
}

# One pass over the env chain for a compose file, last assignment wins.
# ENV_MAP_SRC[key] is "shared" (project .env) or "service"; ENV_MAP_LINE[key] is the raw line.
LoadEnvMap() {
    local compose_file="$1" f
    ENV_MAP_SRC=()
    ENV_MAP_LINE=()
    if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
        LoadEnvMapFile "$envFile" shared
    fi
    while IFS= read -r f; do
        [[ -n "$f" ]] && LoadEnvMapFile "$f" service
    done < <(ServiceEnvFiles "$compose_file")
}

# Split a raw env value the way Compose reads it (no subshell). Sets ENV_RAW_QUOTE
# to ' or " or empty, and ENV_RAW_TEXT to the value without its quotes. Text after
# the closing quote, or after whitespace + # on an unquoted value, is a comment.
EnvRawValue() {
    local raw="$1" rest i
    raw="${raw#"${raw%%[![:space:]]*}"}"
    ENV_RAW_QUOTE=""
    case "$raw" in
        \'*\'*)
            rest="${raw:1}"
            ENV_RAW_QUOTE="'"
            ENV_RAW_TEXT="${rest%%\'*}"
            return 0
            ;;
        \"*\"*)
            rest="${raw:1}"
            for ((i = 0; i < ${#rest}; i++)); do
                [[ "${rest:i:1}" == '"' ]] && break
                [[ "${rest:i:1}" == '\' ]] && i=$((i + 1))
            done
            ENV_RAW_QUOTE='"'
            ENV_RAW_TEXT="${rest:0:i}"
            ENV_RAW_TEXT="${ENV_RAW_TEXT//\\\"/\"}"
            return 0
            ;;
    esac
    if [[ "$raw" =~ [[:space:]]# ]]; then
        raw="${raw%%"${BASH_REMATCH[0]}"*}"
    fi
    ENV_RAW_TEXT="${raw%"${raw##*[![:space:]]}"}"
}

# EnvGet <name>: sets ENV_GOT from loaded env files, else the exported shell
# environment. Exit 1 when neither has it.
EnvGet() {
    if [[ -n "${ENV_VAL[$1]+x}" ]]; then
        ENV_GOT="${ENV_VAL[$1]}"
        return 0
    fi
    if [[ -n "${SHELL_ENV[$1]+x}" ]]; then
        ENV_GOT="${SHELL_ENV[$1]}"
        return 0
    fi
    ENV_GOT=""
    return 1
}

# Parse one env file into ENV_VAL without executing it (last assignment wins).
# Unquoted and double-quoted values expand like Compose; single-quoted stay literal.
# With "settings", script setting keys (APPS, COMPOSE_FILE, ...) also become shell
# variables. Other keys stay in ENV_VAL so they cannot overwrite script state.
LoadEnvValues() {
    local file="$1" settings="${2:-}" line key
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        line="${line#export }"
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"
        EnvRawValue "${BASH_REMATCH[2]}"
        if [[ "$ENV_RAW_QUOTE" == "'" ]]; then
            ENV_VAL["$key"]="$ENV_RAW_TEXT"
        else
            ExpandComposeInto "$ENV_RAW_TEXT"
            ENV_VAL["$key"]="$EXPANDED"
        fi
        if [[ -n "$settings" ]] && IsScriptSettingKey "$key"; then
            printf -v "$key" '%s' "${ENV_VAL[$key]}"
        fi
    done < "$file"
}

# Load project then service env files into ENV_VAL (last wins).
LoadEnvValuesForService() {
    local compose_file="$1"
    local file

    if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
        LoadEnvValues "$envFile"
    fi
    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        LoadEnvValues "$file"
    done < <(ServiceEnvFiles "$compose_file")
}

EnvsFill() {
    local file="$1"
    local target="$APPS/$folder/.env"
    local name answer created=0
    local -a missing=()

    LoadEnvMap "$file"
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        [[ -z "${ENV_MAP_SRC[$name]:-}" ]] && missing+=("$name")
    done < <(ComposeVarNames "$file" | LC_ALL=C sort -u)

    if [[ ${#missing[@]} -eq 0 ]]; then
        Say ok "All compose vars are set for $folder."
        return 0
    fi

    Say info "$folder · ${#missing[@]} unset"
    for name in "${missing[@]}"; do
        printf "  %b%s%b=\n" "$c_teal" "$name" "$c_reset"
    done
    printf "\n"
    answer="$(Ask "Add these to $folder/.env with empty values? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left $folder/.env unchanged."
        return 0
    fi
    if [[ ! -f "$target" ]]; then
        printf '# %s service env\n' "$folder" >"$target" || {
            Say bad "Could not create $target."
            exit 1
        }
        created=1
        Say ok "Created $target"
    fi
    {
        printf '\n# filled by dc envs fill\n'
        for name in "${missing[@]}"; do
            printf '%s=\n' "$name"
        done
    } >>"$target" || {
        Say bad "Could not write $target."
        exit 1
    }
    Say ok "Added ${#missing[@]} key(s) to $target."
    answer="$(Ask "Edit $folder/.env now? [Y/n]")"
    if [[ -z "$answer" || "$answer" == [yY] ]]; then
        OpenEditor "$target"
    elif [[ "$created" -eq 1 ]]; then
        Say next "dc env $folder"
    fi
}

# envs extract: plain values under environment: move to the service .env.
# EX_LINES is the compose file, one element per line with its line ending, so
# lines that are not rewritten stay byte for byte. EX_OLD and EX_NEW are the
# rewritten lines, EX_KEYS and EX_VAL the keys to add, EX_LEFT what is skipped.
EX_LINES=() EX_APP=() EX_OLD=() EX_NEW=() EX_KEYS=() EX_LEFT=() EX_ENVFILE=()
EX_TMP=""
declare -A EX_VAL=() EX_USED=()

# ExtractYamlRetypes <raw value>: an unquoted map value that YAML reads as a
# number, true/false, or date and may print differently (1.10 is 1.1, 010 is 8).
ExtractYamlRetypes() {
    local v="$1"
    [[ "$v" =~ ^(0|-?[1-9][0-9]{0,17})$ ]] && return 1
    [[ "$v" =~ ^-?(0|[1-9][0-9]{0,8})\.[0-9]{0,5}[1-9]$ ]] && return 1
    [[ "$v" == true || "$v" == false ]] && return 1
    [[ "${v,,}" == true || "${v,,}" == false ]] && return 0
    [[ "$v" =~ ^[-+]?[0-9][0-9_]*$ ]] && return 0
    [[ "$v" =~ ^[-+]?(\.[0-9]+|[0-9][0-9_]*\.?[0-9_]*)([eE][-+]?[0-9]+)?$ ]] && return 0
    [[ "$v" =~ ^[-+]?0[xXoObB][0-9a-fA-F_]+$ || "${v,,}" =~ ^[-+]?\.(inf|nan)$ ]] && return 0
    [[ "$v" =~ ^[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}([Tt\ ].*)?$ ]]
}

# ExtractKey <env name> <value>: sets UKEY to the variable for that value. An
# env file key that already holds the same value is used as is; a name that is
# taken in any other way gets _2, _3, ...
ExtractKey() {
    local name="$1" val="$2" base n=2
    case "$name" in
        PUID|PGID|TZ)
            if [[ -n "${ENV_MAP_SRC[$name]:-}" && "${ENV_VAL[$name]-}" == "$val" && "${SHELL_ENV[$name]-$val}" == "$val" ]]; then
                UKEY="$name"
                return 0
            fi
            ;;
    esac
    base="$(ImportEnvName "$name")"
    [[ "$base" == "${A_PREFIX}_"* ]] || base="${A_PREFIX}_$base"
    UKEY="$base"
    while :; do
        if [[ -z "${EX_VAL[$UKEY]+x}" ]]; then
            if [[ -n "${ENV_MAP_SRC[$UKEY]:-}" ]]; then
                [[ "${ENV_VAL[$UKEY]-}" == "$val" && "${SHELL_ENV[$UKEY]-$val}" == "$val" ]] && return 0
            elif [[ -z "${SHELL_ENV[$UKEY]+x}" && -z "${EX_USED[$UKEY]+x}" ]]; then
                break
            fi
        fi
        UKEY="${base}_$n"
        n=$((n + 1))
    done
    EX_KEYS+=("$UKEY")
    EX_VAL["$UKEY"]="$val"
}

# ExtractEntry <line index> <line without its ending> <line ending> <multi 0|1>
# One entry under environment:, as "- KEY=value" or "KEY: value".
ExtractEntry() {
    local i="$1" line="$2" eol="$3" multi="$4"
    local style pre raw q="" tail name val literal new
    local list_re='^([[:space:]]*-[[:space:]]+)(.*)$'
    local map_re='^([[:space:]]*["'\'']?([A-Za-z_][A-Za-z0-9_.-]*)["'\'']?[[:space:]]*:)([[:space:]]+(.*))?$'
    if [[ "$line" =~ $list_re ]]; then
        style="list" pre="${BASH_REMATCH[1]}" raw="${BASH_REMATCH[2]}"
    elif [[ "$line" =~ $map_re ]]; then
        style="map" pre="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}" raw="${BASH_REMATCH[4]}"
    else
        [[ "$line" =~ ^[[:space:]]*\<\<: ]] && EX_LEFT+=("$A_KEY: values merged from a YAML anchor (<<)")
        return 0
    fi
    ImportScalar "$raw"
    val="$SC"
    [[ "$raw" == \"* || "$raw" == \'* ]] && q="${raw:0:1}"
    if [[ -n "$q" ]]; then
        tail="$SC_TAIL"
    else
        tail="${raw:${#SC}}"
    fi
    if [[ "$style" == "list" ]]; then
        # "- KEY" alone passes the shell value through.
        [[ "$val" == *=* ]] || return 0
        name="${val%%=*}"
        val="${val#*=}"
        name="${name#[\"\']}"
        if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]]; then
            EX_LEFT+=("$A_KEY: an entry with a name dc cannot read (line $((i + 1)))")
            return 0
        fi
    fi
    if [[ "$multi" -eq 1 ]]; then
        EX_LEFT+=("$A_KEY: $name (value spans lines)")
        return 0
    fi
    [[ -n "$val" ]] || return 0
    [[ "$val" =~ ^\$([A-Za-z_][A-Za-z0-9_]*|\{[^{}]*\})$ ]] && return 0
    literal="${val//\$\$/}"
    if [[ "$literal" == *'$'* ]]; then
        EX_LEFT+=("$A_KEY: $name (already uses a variable)")
        return 0
    fi
    literal="${val//\$\$/\$}"
    if [[ "$style" == "map" && -z "$q" ]]; then
        case "$val" in
            "~"|null|Null|NULL) return 0 ;;
            [\&\*\!\|\>\[\{]*)
                EX_LEFT+=("$A_KEY: $name (YAML anchor, tag, or block)")
                return 0
                ;;
        esac
        if ExtractYamlRetypes "$val"; then
            EX_LEFT+=("$A_KEY: $name (YAML may read $val as another value; put quotes around it first)")
            return 0
        fi
    fi
    # Escapes ImportUnquote does not know, and values a .env line cannot hold.
    if [[ "$q" == '"' && "${raw//\\[\\\"nt\/ ]/}" == *\\* ]] \
        || [[ "$literal" == *$'\n'* || "$literal" == *\\ ]] \
        || [[ "$literal" == *\'* && "$literal" =~ [\"\\\$] ]]; then
        EX_LEFT+=("$A_KEY: $name (quotes or escapes a .env line cannot hold)")
        return 0
    fi
    ExtractKey "$name" "$literal"
    if [[ "$style" == "list" ]]; then
        new="$pre$q$name=\${$UKEY}$q$tail"
    else
        new="$pre \"\${$UKEY}\"$tail"
    fi
    EX_APP+=("$A_KEY")
    EX_OLD+=("${line#"${line%%[![:space:]]*}"}")
    EX_NEW+=("${new#"${new%%[![:space:]]*}"}")
    EX_LINES[i]="$new$eol"
}

# ExtractEnvFileLine <text>: note the app when env_file: loads the service .env.
ExtractEnvFileLine() {
    local word text="${1//[][,\{\}\"\']/ }"
    local -a words=()
    read -ra words <<<"$text"
    for word in "${words[@]}"; do
        [[ "$word" == \#* ]] && return 0
        case "$word" in
            .env|./.env|"\${APPS}/$folder/.env"|"\$APPS/$folder/.env"|"$APPS/$folder/.env")
                [[ " ${EX_ENVFILE[*]} " == *" $A_KEY "* ]] || EX_ENVFILE+=("$A_KEY")
                ;;
        esac
    done
}

# Read a compose file and fill the EX_ lists. Same indent reading as import;
# only environment: directly under an app counts, never build args or labels.
ExtractScan() {
    local file="$1" line body eol trimmed indent kind name i j n next rest
    local in_svc=0 svc_indent=-1 prop_indent=-1 item_indent=-1 prop="" multi
    EX_APP=() EX_OLD=() EX_NEW=() EX_KEYS=() EX_LEFT=() EX_ENVFILE=()
    EX_VAL=()
    EX_USED=()
    while IFS= read -r name; do
        [[ -n "$name" ]] && EX_USED["$name"]=1
    done < <(ComposeVarNames "$file")
    IMPORT_APPS=()
    IMPORT_HOSTNET=()
    while IFS=$'\t' read -r kind name; do
        [[ "$kind" == "app" ]] && IMPORT_APPS+=("$name")
    done < <(ImportScanApps "$(<"$file")")
    ImportResetApp
    mapfile EX_LINES <"$file"
    n=${#EX_LINES[@]}
    for ((i = 0; i < n; i++)); do
        line="${EX_LINES[i]}"
        body="${line%$'\n'}"
        body="${body%$'\r'}"
        eol="${line:${#body}}"
        trimmed="${body#"${body%%[! ]*}"}"
        indent=$(( ${#body} - ${#trimmed} ))
        [[ -z "${trimmed//[[:space:]]/}" || "$trimmed" == \#* ]] && continue
        if (( indent == 0 )); then
            in_svc=0
            [[ "$trimmed" =~ ^services[[:space:]]*: ]] && in_svc=1
            svc_indent=-1
            prop=""
            continue
        fi
        (( in_svc == 1 )) || continue
        (( svc_indent < 0 )) && svc_indent=$indent
        if (( indent <= svc_indent )); then
            ImportStartApp "$body"
            prop_indent=-1
            prop=""
            continue
        fi
        (( prop_indent < 0 )) && prop_indent=$indent
        # A list may sit at the same indent as its key.
        if (( indent < prop_indent )) || { (( indent == prop_indent )) && [[ "$trimmed" != "-" && "$trimmed" != "- "* ]]; }; then
            prop="${trimmed%%:*}"
            prop="${prop%"${prop##*[![:space:]]}"}"
            prop="${prop//[\"\']/}"
            rest="${trimmed#*:}"
            rest="${rest#"${rest%%[![:space:]]*}"}"
            item_indent=-1
            case "$prop" in
                environment)
                    if [[ -n "$rest" && "$rest" != \#* && ! "$rest" =~ ^\&[^[:space:]]+[[:space:]]*(#.*)?$ ]]; then
                        [[ "$rest" =~ ^(\{[[:space:]]*\}|\[[[:space:]]*\]) ]] \
                            || EX_LEFT+=("$A_KEY: environment is a one-line list or a YAML alias")
                        prop=""
                    fi
                    ;;
                env_file) ExtractEnvFileLine "$rest" ;;
            esac
            continue
        fi
        if [[ "$prop" == "env_file" ]]; then
            ExtractEnvFileLine "$trimmed"
            continue
        fi
        [[ "$prop" == "environment" ]] || continue
        (( item_indent < 0 )) && item_indent=$indent
        (( indent == item_indent )) || continue
        multi=0
        for ((j = i + 1; j < n; j++)); do
            next="${EX_LINES[j]%$'\n'}"
            next="${next%$'\r'}"
            rest="${next#"${next%%[! ]*}"}"
            [[ -z "${rest//[[:space:]]/}" || "$rest" == \#* ]] && continue
            (( ${#next} - ${#rest} > item_indent )) && multi=1
            break
        done
        ExtractEntry "$i" "$body" "$eol" "$multi"
    done
}

# ExtractRender <compose file> <service .env to use>: docker compose config as
# if both files were already in the service folder.
ExtractRender() {
    local file="$1" env="$2" target="$APPS/$folder/.env" f
    local -a args=(--project-directory "$APPS/$folder" --file "$file" --env-file "$envFile")
    local -a files=()
    mapfile -t files < <({ EnvFilesInDir "$APPS/$folder"; printf '%s\n' "$target"; } | LC_ALL=C sort -u)
    for f in "${files[@]}"; do
        [[ "$f" == "$target" ]] && f="$env"
        [[ -f "$f" ]] && args+=(--env-file "$f")
    done
    "${DockerCmd[@]}" "${args[@]}" --profile '*' config </dev/null
}

# Compare what Compose reads before and after. Sets EX_SAME to 1 when equal, 0
# when it could not be checked, and returns 1 when the change must not be made.
ExtractVerify() {
    local file="$1" target="$2" line
    EX_SAME=0
    if ! ( CheckDockerCompose ) >/dev/null 2>&1; then
        Say info "Docker Compose not found here; skipped the compose check."
        return 0
    fi
    CheckDockerCompose
    if ! ExtractRender "$file" "$target" >"$EX_TMP/before" 2>/dev/null; then
        Say warn "The compose file does not pass docker compose config as it is now, so the result was not checked."
        Say next "dc config $folder"
        return 0
    fi
    if ! ExtractRender "$EX_TMP/compose" "$EX_TMP/env" >"$EX_TMP/after" 2>"$EX_TMP/err"; then
        Say bad "The new files do not pass docker compose config. Nothing written."
        while IFS= read -r line; do
            printf '     %s\n' "$line"
        done <"$EX_TMP/err"
        return 1
    fi
    if ! cmp -s "$EX_TMP/before" "$EX_TMP/after"; then
        Say bad "Compose would read some values differently after this. Nothing written."
        while IFS= read -r line; do
            printf '     %s\n' "$line"
        done < <(diff "$EX_TMP/before" "$EX_TMP/after" | grep '^[<>]')
        return 1
    fi
    EX_SAME=1
    Say ok "docker compose config: same result before and after"
}

# ExtractWrite <new content> <file>: back up, then write in place so owner and
# mode stay. Puts the old content back when the write fails.
ExtractWrite() {
    local src="$1" dest="$2" backup=""
    if [[ -f "$dest" ]]; then
        if ! backup="$(BackupPathFor "$dest")" || ! cp -p -- "$dest" "$backup"; then
            Say bad "Could not back up $dest. Left it unchanged."
            return 1
        fi
        Say info "Backup: $backup"
    fi
    if ! cat -- "$src" >"$dest"; then
        [[ -n "$backup" ]] && cat -- "$backup" >"$dest"
        Say bad "Could not write $dest."
        return 1
    fi
}

EnvsExtract() {
    local file="$1" target="$APPS/$folder/.env" base i key app="" answer eol=$'\n'
    base="$(basename "$file")"
    LoadEnvValuesForService "$file"
    LoadEnvMap "$file"
    ExtractScan "$file"

    for ((i = 0; i < ${#EX_OLD[@]}; i++)); do
        if [[ "$i" -eq 0 ]]; then
            Say info "$folder/$base · ${#EX_OLD[@]} plain value(s)"
        fi
        if [[ "${EX_APP[i]}" != "$app" ]]; then
            app="${EX_APP[i]}"
            printf '    %b%s%b\n' "$c_bold" "$app" "$c_reset"
        fi
        printf '    %b- %b' "$c_red" "$c_reset"
        printf '%s\n' "${EX_OLD[i]}"
        printf '    %b+ %b' "$c_green" "$c_reset"
        printf '%s\n' "${EX_NEW[i]}"
    done
    [[ ${#EX_OLD[@]} -gt 0 ]] && printf '\n'
    if [[ ${#EX_LEFT[@]} -gt 0 ]]; then
        Say warn "Left as is:"
        printf '    %s\n' "${EX_LEFT[@]}"
        printf '\n'
    fi
    if [[ ${#EX_OLD[@]} -eq 0 ]]; then
        Say ok "No plain environment values to move in $folder."
        return 0
    fi
    if [[ ${#EX_KEYS[@]} -gt 0 ]]; then
        Say info "Add to $folder/.env"
        for key in "${EX_KEYS[@]}"; do
            printf '    %b%s%b=%s\n' "$c_teal" "$key" "$c_reset" "$(ImportEnvFileValue "${EX_VAL[$key]}")"
        done
        printf '\n'
    fi

    EX_TMP="$(mktemp -d)" || exit 1
    trap 'rm -rf "$EX_TMP"' EXIT
    printf '%s' "${EX_LINES[@]}" >"$EX_TMP/compose" || exit 1
    if [[ -f "$target" ]]; then
        cat -- "$target" >"$EX_TMP/env" || exit 1
        grep -q $'\r$' "$target" && eol=$'\r\n'
        [[ -s "$target" && -n "$(tail -c 1 "$target")" ]] && printf '%s' "$eol" >>"$EX_TMP/env"
    else
        printf '# %s service env\n' "$folder" >"$EX_TMP/env" || exit 1
    fi
    if [[ ${#EX_KEYS[@]} -gt 0 ]]; then
        {
            printf '%s# moved from %s by dc envs extract%s' "$eol" "$base" "$eol"
            for key in "${EX_KEYS[@]}"; do
                printf '%s=%s%s' "$key" "$(ImportEnvFileValue "${EX_VAL[$key]}")" "$eol"
            done
        } >>"$EX_TMP/env" || exit 1
    fi
    ExtractVerify "$file" "$target" || exit 1
    if [[ ${#EX_KEYS[@]} -gt 0 && ${#EX_ENVFILE[@]} -gt 0 ]]; then
        EX_SAME=0
        Say warn "env_file loads $folder/.env into: ${EX_ENVFILE[*]}"
        Say warn "Those containers also get the new keys, and dc up recreates them."
    fi

    answer="$(Ask "Change ${#EX_OLD[@]} line(s) in $base and add ${#EX_KEYS[@]} key(s) to $folder/.env? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left $folder unchanged."
        return 0
    fi
    # .env first: an extra key is harmless, a compose file without its keys is not.
    if [[ ${#EX_KEYS[@]} -gt 0 ]]; then
        ExtractWrite "$EX_TMP/env" "$target" || exit 1
        Say ok "Added ${#EX_KEYS[@]} key(s) to $target"
    fi
    ExtractWrite "$EX_TMP/compose" "$file" || exit 1
    Say ok "Changed ${#EX_OLD[@]} line(s) in $file"
    [[ "$EX_SAME" -eq 1 ]] && Say info "Running containers do not need a restart."
    Say next "dc envs $folder values"
}

Envs() {
    local file show_values=0 do_fill=0 do_extract=0 arg name source value rank from foot prev=""
    local -a names=() rows=()
    local missing=0

    for arg in "${EXTRA_ARGS[@]}"; do
        case "$arg" in
            values|--values|-v) show_values=1 ;;
            fill|--fill) do_fill=1 ;;
            extract|--extract) do_extract=1 ;;
            *)
                Say bad "Unknown argument: $arg"
                Say next "dc envs plex"
                Say next "dc envs plex values"
                Say next "dc envs plex fill"
                Say next "dc envs plex extract"
                exit 1
                ;;
        esac
    done
    if (( show_values + do_fill + do_extract > 1 )); then
        Say bad "Use one of values, fill, or extract."
        exit 1
    fi
    if ! ValidServiceName "${folder:-}"; then
        Say bad "Envs needs a service name."
        Say next "dc envs plex"
        Say next "dc envs plex values"
        Say next "dc envs plex fill"
        Say next "dc envs plex extract"
        exit 1
    fi
    RequireComposeFile "$APPS/$folder"
    file="$SVC_COMPOSE"
    if [[ "$do_fill" -eq 1 ]]; then
        Banner "envs"
        EnvsFill "$file"
        return 0
    fi
    if [[ "$do_extract" -eq 1 ]]; then
        Banner "envs"
        EnvsExtract "$file"
        return 0
    fi
    while IFS= read -r name; do
        [[ -n "$name" ]] && names+=("$name")
    done < <(ComposeVarNames "$file" | LC_ALL=C sort -u)
    if [[ ${#names[@]} -eq 0 ]]; then
        Say info "No env vars in $folder compose file."
        return 0
    fi
    if [[ "$show_values" -eq 1 ]]; then
        LoadEnvValuesForService "$file"
    fi
    LoadEnvMap "$file"
    for name in "${names[@]}"; do
        source="${ENV_MAP_SRC[$name]:-}"
        case "$source" in
            shared) rank=1 ;;
            service) rank=2 ;;
            *)
                rank=3
                source="-"
                ;;
        esac
        rows+=("${rank}|${source}|${name}")
    done
    printf "\n"
    if [[ "$show_values" -eq 1 ]]; then
        TableNew "lll" "Variable" "From" "Value"
    else
        TableNew "ll" "Variable" "From"
    fi
    while IFS='|' read -r rank source name; do
        [[ -n "$name" ]] || continue
        # A rule separates shared, service, and unset variables.
        [[ -n "$prev" && "$rank" != "$prev" ]] && TableRule
        prev="$rank"
        value="${e_dim}-${e_reset}"
        case "$source" in
            service) from="${e_teal}service${e_reset}" ;;
            shared) from="shared" ;;
            *)
                missing=$((missing + 1))
                from="${e_yellow}unset${e_reset}"
                ;;
        esac
        if [[ "$show_values" -eq 1 ]]; then
            [[ "$source" != "-" ]] && EnvGet "$name" && value="$ENV_GOT"
            TableRow "$name" "$from" "$value"
        else
            TableRow "$name" "$from"
        fi
    done < <(printf '%s\n' "${rows[@]}" | LC_ALL=C sort -t '|' -k1,1n -k3,3)
    TableEnd
    foot="$folder · ${#names[@]} variable(s)"
    if [[ "$missing" -gt 0 ]]; then
        NextCmd "dc envs $folder fill"
        Foot "$foot · ${e_yellow}${missing} unset in shared or service env files${e_reset}    $NEXT_TEXT"
    else
        Foot "$foot · ${e_green}all set${e_reset}"
    fi
}

# Names referenced in env values (${VAR} / $VAR), one awk pass. Follows EnvRawValue:
# single-quoted values are literal, and quotes or " #" end the value. Skips $$.
EnvFileRefNames() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    awk '
        {
            sub(/\r$/, "")
            sub(/^[[:space:]]+/, "")
            if ($0 == "" || substr($0, 1, 1) == "#") next
            sub(/^export[[:space:]]+/, "")
            if (!match($0, /^[A-Za-z_][A-Za-z0-9_]*=/)) next
            v = substr($0, RLENGTH + 1)
            sub(/^[[:space:]]+/, "", v)
            if (substr(v, 1, 1) == "'\''") next
            if (substr(v, 1, 1) == "\"") {
                v = substr(v, 2)
                if (i = index(v, "\"")) v = substr(v, 1, i - 1)
            } else if (match(v, /[[:space:]]#/)) {
                v = substr(v, 1, RSTART - 1)
            }
            gsub(/[$][$]/, "", v)
            while (match(v, /[$][{]?[A-Za-z_][A-Za-z0-9_]*/)) {
                n = substr(v, RSTART, RLENGTH)
                v = substr(v, RSTART + RLENGTH)
                sub(/^[$][{]?/, "", n)
                if (!(n in seen)) { seen[n] = 1; print n }
            }
        }
    ' "$file"
}

Where() {
    local var dir path compose_file in_compose in_env label state name
    local -a names=() rows=()
    local defined=""

    var="${WHERE_VAR:-}"
    if [[ -z "$var" ]]; then
        var="${EXTRA_ARGS[0]:-}"
    fi
    if [[ -z "$var" && -n "${folder:-}" && "$folder" != "all" ]]; then
        var="$folder"
    fi
    if [[ ${#EXTRA_ARGS[@]} -gt 1 ]]; then
        Say bad "Where takes one env var name."
        Say next "dc where MEDIA"
        exit 1
    fi
    if [[ -z "$var" || ! "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        Say bad "Where needs an env var name."
        Say next "dc where MEDIA"
        exit 1
    fi
    if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
        LoadEnvMapFile "$envFile" shared
        [[ -n "${ENV_MAP_SRC[$var]+x}" ]] && defined="shared"
    fi
    BuildServiceIndex
    for path in "${IDX_NAMES[@]}"; do
        state="${IDX_STATE[$path]}"
        [[ "$state" == "archived" ]] && continue
        in_compose=0
        in_env=0
        [[ "${IDX_CREFS[$path]}" == *" $var "* ]] && in_compose=1
        [[ "${IDX_EREFS[$path]}" == *" $var "* ]] && in_env=1
        if [[ "$in_compose" -eq 0 && "$in_env" -eq 0 ]]; then
            continue
        fi
        if [[ "$in_compose" -eq 1 && "$in_env" -eq 1 ]]; then
            label="compose, env"
        elif [[ "$in_compose" -eq 1 ]]; then
            label="compose"
        else
            label="env"
        fi
        names+=("$path")
        rows+=("${path}|${state}|${label}")
    done
    printf "\n"
    if [[ -n "$defined" ]]; then
        Foot "${e_bold}${var}${e_reset} ${e_dim}· defined in shared${e_reset}"
    else
        Foot "${e_bold}${var}${e_reset}"
    fi
    if [[ ${#names[@]} -eq 0 ]]; then
        Foot "${e_dim}Not referenced by any service.${e_reset}"
        return 0
    fi
    TableNew "lll" "Service" "State" "Used in"
    while IFS='|' read -r name state label; do
        [[ -n "$name" ]] || continue
        if [[ "$state" == "enabled" ]]; then
            TableRow "${e_green}✔${e_reset} $name" "${e_green}enabled${e_reset}" "$label"
        else
            TableRow "${e_dim}○ ${name}${e_reset}" "${e_dim}disabled${e_reset}" "$label"
        fi
    done < <(printf '%s\n' "${rows[@]}" | LC_ALL=C sort -t '|' -k1,1)
    TableEnd
    Foot "${#names[@]} service(s) use $var"
}

IsScriptSettingKey() {
    case "$1" in
        APPS|ARCHIVE|COMPOSE_FILE|COMPOSE_FILE_DISABLED|STUB_FILE|STARTING_PORT) return 0 ;;
        *) return 1 ;;
    esac
}

# Compose and the Docker CLI read these from the environment, never via ${}.
IsRuntimeEnvKey() {
    case "$1" in
        COMPOSE_*|DOCKER_HOST|DOCKER_CONTEXT|DOCKER_CONFIG|DOCKER_CLIENT_TIMEOUT|DOCKER_BUILDKIT|DOCKER_DEFAULT_PLATFORM|DOCKER_TLS_VERIFY|DOCKER_CERT_PATH) return 0 ;;
        *) return 1 ;;
    esac
}

EnvFileKeys() {
    local file="$1" line key
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        line="${line#export }"
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
        key="${BASH_REMATCH[1]}"
        IsScriptSettingKey "$key" && continue
        IsRuntimeEnvKey "$key" && continue
        printf '%s\n' "$key"
    done < "$file"
}

Unused() {
    local dir f key name source width answer removed=0 compose_file backup
    local spin='|/-\' tick=0
    local -A def_from=()
    local -A def_files=()
    local -A referenced=()
    local -A touched=()
    local -a unused_keys=() all_dirs=()


    UnusedSpin() {
        local msg="$1"
        [[ -t 2 ]] || return 0
        tick=$(( (tick + 1) % 4 ))
        printf '\r\033[K  %b%s%b  %s' "$c_teal" "${spin:tick:1}" "$c_reset" "$msg" >&2
    }
    UnusedSpinClear() {
        [[ -t 2 ]] || return 0
        printf '\r\033[K' >&2
    }

    AddUnusedDef() {
        local k="$1" src="$2" file="$3"
        IsScriptSettingKey "$k" && return 0
        IsRuntimeEnvKey "$k" && return 0
        if [[ -z "${def_from[$k]+x}" ]]; then
            def_from["$k"]="$src"
        else
            case ", ${def_from[$k]}, " in
                *", $src, "*) ;;
                *) def_from["$k"]="${def_from[$k]}, $src" ;;
            esac
        fi
        if [[ -z "${def_files[$k]+x}" ]]; then
            def_files["$k"]="$file"
        elif [[ $'\n'"${def_files[$k]}"$'\n' != *$'\n'"$file"$'\n'* ]]; then
            def_files["$k"]="${def_files[$k]}"$'\n'"$file"
        fi
    }

    MarkReferenced() {
        local n="$1"
        [[ -n "$n" ]] || return 0
        referenced["$n"]=1
    }

    while IFS= read -r dir; do
        [[ -n "$dir" ]] && all_dirs+=("$dir")
    done < <(ServiceDirs; ArchivedServiceDirs)

    UnusedSpin "Reading env files"
    if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
        while IFS= read -r key; do
            [[ -n "$key" ]] || continue
            AddUnusedDef "$key" "shared" "$envFile"
        done < <(EnvFileKeys "$envFile")
        while IFS= read -r key; do
            MarkReferenced "$key"
        done < <(EnvFileRefNames "$envFile")
    fi
    for dir in "${all_dirs[@]}"; do
        name="$(basename "$dir")"
        UnusedSpin "Reading $name"
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            while IFS= read -r key; do
                [[ -n "$key" ]] || continue
                AddUnusedDef "$key" "$name" "$f"
            done < <(EnvFileKeys "$f")
            while IFS= read -r key; do
                MarkReferenced "$key"
            done < <(EnvFileRefNames "$f")
        done < <(EnvFilesInDir "$dir")
    done

    for dir in "${all_dirs[@]}"; do
        name="${dir%/}"
        name="${name##*/}"
        FindComposeFile "$dir" || continue
        compose_file="$SVC_COMPOSE"
        UnusedSpin "Scanning $name"
        while IFS= read -r key; do
            MarkReferenced "$key"
        done < <(ComposeVarNames "$compose_file")
    done
    # dc create and dc add write these templates later; keep the keys they need.
    while IFS= read -r key; do
        MarkReferenced "$key"
    done < <(ComposeVarNames "$STUB_FILE"; AddAppBlock app app image APP app | ComposeVarNamesStdin)

    for key in "${!def_from[@]}"; do
        [[ -n "${referenced[$key]+x}" ]] && continue
        unused_keys+=("$key")
    done
    UnusedSpinClear

    if [[ ${#unused_keys[@]} -eq 0 ]]; then
        Say info "No unused env vars."
        return 0
    fi

    printf "\n"
    TableNew "ll" "Key" "From"
    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        TableRow "$key" "${def_from[$key]}"
    done < <(printf '%s\n' "${unused_keys[@]}" | LC_ALL=C sort -u)
    TableEnd
    Foot "${e_yellow}${#unused_keys[@]} unused${e_reset}"

    answer="$(Ask "Remove these unused env vars? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left unused keys in place."
        return 0
    fi

    for key in "${unused_keys[@]}"; do
        while IFS= read -r f; do
            [[ -n "$f" ]] && touched["$f"]=1
        done < <(printf '%s\n' "${def_files[$key]}")
    done
    for f in "${!touched[@]}"; do
        if ! backup="$(BackupPathFor "$f")" || ! cp -p -- "$f" "$backup"; then
            Say bad "Could not back up $f. Nothing removed."
            exit 1
        fi
        Say info "Backup: $backup"
    done

    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            RemoveEnvKeyInFile "$f" "$key" || {
                Say bad "Could not update $f."
                exit 1
            }
        done < <(printf '%s\n' "${def_files[$key]}")
        removed=$((removed + 1))
    done < <(printf '%s\n' "${unused_keys[@]}" | LC_ALL=C sort -u)
    Say ok "Removed $removed unused env var(s)."
}

TrimField() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    if [[ "$s" == \"*\" && "$s" == *\" ]]; then
        s="${s:1:${#s}-2}"
    elif [[ "$s" == \'*\' && "$s" == *\' ]]; then
        s="${s:1:${#s}-2}"
    fi
    printf '%s' "$s"
}

SkippedMounts() {
    local file="$1" service_dir="$2"
    local line item expanded hostpart indent vol_indent=0 in_vol=0
    local -A seen=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        if [[ "$in_vol" -eq 0 ]]; then
            if [[ "$line" =~ ^([[:space:]]*)volumes:[[:space:]]*$ ]]; then
                in_vol=1
                vol_indent="${#BASH_REMATCH[1]}"
            fi
            continue
        fi
        [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ "$line" =~ ^([[:space:]]*) ]]; then
            indent="${#BASH_REMATCH[1]}"
        else
            indent=0
        fi
        if [[ "$indent" -le "$vol_indent" ]]; then
            in_vol=0
            if [[ "$line" =~ ^([[:space:]]*)volumes:[[:space:]]*$ ]]; then
                in_vol=1
                vol_indent="${#BASH_REMATCH[1]}"
            fi
            continue
        fi
        if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*(.*)$ ]]; then
            item="$(TrimField "${BASH_REMATCH[1]}")"
        elif [[ "$line" =~ ^[[:space:]]*source:[[:space:]]*(.*)$ ]]; then
            item="$(TrimField "${BASH_REMATCH[1]}")"
        else
            continue
        fi
        [[ -z "$item" || "$item" == "type:"* || "$item" == "target:"* ]] && continue
        ExpandComposeInto "$item"
        [[ -n "$EXPANDED" ]] && item="$EXPANDED"
        if [[ "$item" == *:* ]]; then
            hostpart="$(TrimField "${item%%:*}")"
        else
            hostpart="$(TrimField "$item")"
        fi
        [[ -z "$hostpart" || -n "${seen[$hostpart]+x}" ]] && continue
        seen["$hostpart"]=1
        case "$hostpart" in
            "$service_dir"|"$service_dir"/*|.|./*) ;;
            *..*|/*|~*) printf '%s\n' "$hostpart" ;;
            */*) ;;
            *) printf 'volume %s\n' "$hostpart" ;;
        esac
    done < "$file"
}

TarMembersSafe() {
    local archive="$1" service="$2" member part
    local -a parts=()
    local ok=0
    while IFS= read -r member; do
        [[ -z "$member" ]] && continue
        member="${member#./}"
        [[ "$member" == "$service" || "$member" == "$service"/* ]] || return 1
        IFS=/ read -ra parts <<< "$member"
        for part in "${parts[@]}"; do
            [[ -z "$part" ]] && continue
            [[ "$part" == "." || "$part" == ".." ]] && return 1
        done
        ok=1
    done < <(tar -tzf "$archive")
    [[ "$ok" -eq 1 ]]
}

Path() {
    printf 'script=%s\n' "$SCRIPT_PATH"
    printf 'apps=%s\n' "$APPS"
}

RemoteScriptPath() {
    local path="$1"
    path="${path%$'\r'}"
    [[ "$path" == /* && "$path" != *$'\n'* ]] || return 1
    path="${path%/}"
    if [[ "$path" != */compose.sh ]]; then
        path="$path/compose.sh"
    fi
    [[ "$path" == /*/compose.sh ]] || return 1
    printf '%s\n' "$path"
}

RemotePathProgram() {
    cat << 'END'
home="$HOME"
bashrc="$home/.bashrc"
line=""
if [[ -f "$bashrc" ]]; then
    line="$(grep -E '^[[:space:]]*source[[:space:]]+.*dc\.bash' "$bashrc" | tail -n 1 || true)"
fi
if [[ -z "$line" ]]; then
    printf 'error=dc.bash source line was not found in ~/.bashrc\n' >&2
    exit 1
fi
path="${line#*source}"
path="${path%%#*}"
path="${path#"${path%%[![:space:]]*}"}"
path="${path%"${path##*[![:space:]]}"}"
if [[ "$path" == \"*\" && "$path" == *\" ]]; then
    path="${path:1:${#path}-2}"
elif [[ "$path" == \'*\' && "$path" == *\' ]]; then
    path="${path:1:${#path}-2}"
fi
path="${path/#\~/$home}"
case "$path" in
    '$HOME'/*) path="$home/${path#'$HOME'/}" ;;
esac
dir="$(cd "$(dirname "$path")" && pwd)" || exit 1
script="$dir/compose.sh"
if [[ ! -f "$script" ]]; then
    printf 'error=compose.sh was not found next to dc.bash\n' >&2
    exit 1
fi
if [[ "${PATH_ONLY:-}" == 1 ]]; then
    printf '%s\n' "$script"
    exit 0
fi
bash "$script" -a path
END
}

MoveHostOk() {
    local host="$1"
    [[ "$host" =~ ^[A-Za-z0-9._+-]+(@[A-Za-z0-9._-]+)?$ ]]
}

SshConfigUser() {
    local name="$1" file="$HOME/.ssh/config"
    local line matched=0 user="" token
    local -a tokens=()
    [[ -f "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        if [[ "$line" =~ ^[Hh][Oo][Ss][Tt][[:space:]]+(.+)$ ]]; then
            if [[ "$matched" -eq 1 && -n "$user" ]]; then
                printf '%s\n' "$user"
                return 0
            fi
            matched=0
            user=""
            read -ra tokens <<< "${BASH_REMATCH[1]}"
            for token in "${tokens[@]}"; do
                [[ "$token" == "$name" ]] && matched=1
            done
            continue
        fi
        if [[ "$matched" -eq 1 && "$line" =~ ^[Uu][Ss][Ee][Rr][[:space:]]+([^[:space:]]+) ]]; then
            user="${BASH_REMATCH[1]}"
        fi
    done < "$file"
    if [[ "$matched" -eq 1 && -n "$user" ]]; then
        printf '%s\n' "$user"
    fi
}

ResolveHost() {
    local name="$1" file="$HOME/.ssh/compose-hosts" short user saved=""
    if [[ "$name" == *@* ]]; then
        printf '%s\n' "$name"
        return 0
    fi
    if [[ -f "$file" ]]; then
        while read -r short user; do
            if [[ "$short" == "$name" && -n "$user" ]]; then
                printf '%s@%s\n' "$user" "$name"
                return 0
            fi
        done < "$file"
    fi
    saved="$(SshConfigUser "$name")"
    if [[ -n "$saved" ]]; then
        printf '%s@%s\n' "$saved" "$name"
    else
        printf '%s\n' "$name"
    fi
}

WriteSshHostBlock() {
    local config="$HOME/.ssh/config" hosts="$HOME/.ssh/compose-hosts" tmp line inside=0 name user
    tmp="$(mktemp)" || return 1
    if [[ -f "$config" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" == "# begin compose hosts" ]]; then
                inside=1
                continue
            fi
            if [[ "$line" == "# end compose hosts" ]]; then
                inside=0
                continue
            fi
            [[ "$inside" -eq 1 ]] && continue
            printf '%s\n' "$line" >> "$tmp"
        done < "$config"
    fi
    printf '\n# begin compose hosts\n' >> "$tmp"
    if [[ -f "$hosts" ]]; then
        while read -r name user; do
            [[ -n "$name" && -n "$user" ]] || continue
            printf 'Host %s\n    User %s\n' "$name" "$user" >> "$tmp"
        done < "$hosts"
    fi
    printf '# end compose hosts\n' >> "$tmp"
    mv "$tmp" "$config" || return 1
    chmod 600 "$config" || return 1
}

SaveHostUser() {
    local short="$1" user="$2" file="$HOME/.ssh/compose-hosts" tmp line name found=0
    if [[ ! -d "$HOME/.ssh" ]]; then
        mkdir -p "$HOME/.ssh" || return 1
        chmod 700 "$HOME/.ssh" || return 1
    fi
    tmp="$(mktemp)" || return 1
    if [[ -f "$file" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            name="${line%% *}"
            if [[ "$name" == "$short" ]]; then
                printf '%s %s\n' "$short" "$user" >> "$tmp"
                found=1
            else
                printf '%s\n' "$line" >> "$tmp"
            fi
        done < "$file"
    fi
    [[ "$found" -eq 1 ]] || printf '%s %s\n' "$short" "$user" >> "$tmp"
    mv "$tmp" "$file" || return 1
    chmod 600 "$file" || return 1
    WriteSshHostBlock
}

RememberHost() {
    local full="$1" user short current answer
    [[ "$full" == *@* ]] || return 0
    user="${full%%@*}"
    short="${full#*@}"
    [[ -n "$user" && -n "$short" && "$user" != "$full" ]] || return 0
    MoveHostOk "$user" && MoveHostOk "$short" || return 1
    current="$(ResolveHost "$short")"
    if [[ "$current" == "$full" ]]; then
        Say info "$short connects as $full."
        return 0
    fi
    if [[ "$current" == *@* ]]; then
        answer="$(Ask "Use $full instead of $current? [y/N]")"
        [[ "$answer" == [yY] ]] || return 0
    fi
    SaveHostUser "$short" "$user" || return 1
    Say info "$short connects as $full."
}

ComposeHostNames() {
    local file="$HOME/.ssh/compose-hosts" short user
    local -A seen=()
    if [[ -f "$file" ]]; then
        while read -r short user; do
            [[ -n "$short" && -n "$user" ]] || continue
            MoveHostOk "$short" || continue
            [[ -n "${seen[$short]+x}" ]] && continue
            seen["$short"]=1
            printf '%s\n' "$short"
        done < "$file"
    fi
    [[ ${#seen[@]} -gt 0 ]]
}

Hosts() {
    local short full count=0 i pid status=0
    local spin='|/-\' tick=0
    local -a names=() targets=()
    local -a ssh_opts=(-T -o BatchMode=yes -o ConnectTimeout=5 -o GSSAPIAuthentication=no -o PreferredAuthentications=publickey)

    HostSpin() {
        local msg="$1"
        [[ -t 2 ]] || return 0
        tick=$(( (tick + 1) % 4 ))
        printf '\r\033[K  %b%s%b  %s' "$c_teal" "${spin:tick:1}" "$c_reset" "$msg" >&2
    }
    HostSpinClear() {
        [[ -t 2 ]] || return 0
        printf '\r\033[K' >&2
    }

    if [[ -z "${HOME:-}" ]]; then
        Say bad "HOME is not set."
        exit 1
    fi
    while IFS= read -r short; do
        [[ -n "$short" ]] || continue
        full="$(ResolveHost "$short")"
        names+=("$short")
        targets+=("$full")
    done < <(ComposeHostNames)
    count=${#names[@]}
    if [[ "$count" -eq 0 ]]; then
        Say info "No hosts yet."
        Say next "dc host add root@hostname"
        return 0
    fi
    TableNew "lll" "Host" "Connects as" "Move"
    for ((i=0; i<count; i++)); do
        short="${names[$i]}"
        full="${targets[$i]}"
        if ! command -v ssh >/dev/null 2>&1; then
            TableRow "${e_teal}·${e_reset} $short" "$full" "${e_yellow}ssh is not installed${e_reset}"
            continue
        fi
        status=0
        ssh "${ssh_opts[@]}" "$full" true >/dev/null 2>&1 &
        pid=$!
        while kill -0 "$pid" 2>/dev/null; do
            HostSpin "checking $short ($((i + 1))/$count)"
            sleep 0.1
        done
        wait "$pid" || status=$?
        HostSpinClear
        if [[ "$status" -eq 0 ]]; then
            TableRow "${e_green}✔${e_reset} $short" "$full" "${e_green}ok${e_reset}"
        else
            TableRow "${e_red}✘${e_reset} $short" "$full" "${e_red}fail${e_reset}"
        fi
    done
    printf "\n"
    TableEnd
    NextCmd "dc move SERVICE ${names[0]}"
    Foot "${count} host(s)    $NEXT_TEXT"
}

DeleteMovedService() {
    local name="$1" target loc file="" resolved
    if ! resolved="$(ResolveServiceRoot "$name")"; then
        Say bad "Service does not exist."
        return 1
    fi
    target="${resolved%%|*}"
    loc="${resolved##*|}"
    file="$(ServiceComposeFile "$target" || true)"
    if [[ "$loc" == "apps" && -n "$file" ]] && CheckStatus "$name"; then
        Say warn "Stopping it now."
        RunOneCompose "$file" down || return 1
    fi
    Say warn "Deleting folder."
    rm -r -- "$target"
    Say ok "Folder deleted."
}

PROGRESS_TICK=0
ProgressBar() {
    local label="$1" done="$2" total="$3"
    local width=24 pct filled empty bar mark spin='|/-\'
    [[ "$done" =~ ^[0-9]+$ ]] || done=0
    [[ "$total" =~ ^[0-9]+$ && "$total" -gt 0 ]] || total=1
    if [[ "$done" -gt "$total" ]]; then
        done="$total"
    fi
    pct=$(( done * 100 / total ))
    filled=$(( pct * width / 100 ))
    empty=$(( width - filled ))
    printf -v bar '%*s' "$filled" ''
    bar="${bar// /█}"
    printf -v empty '%*s' "$empty" ''
    empty="${empty// /░}"
    mark="${spin:PROGRESS_TICK:1}"
    PROGRESS_TICK=$(( (PROGRESS_TICK + 1) % 4 ))
    printf '\r  %b%s%s%b  %s  %-8s %3d%%' "$c_teal" "$bar" "$empty" "$c_reset" "$mark" "$label" "$pct" >&2
}

# Print paths under $1 that this user cannot read (or enter, for dirs).
UnreadableUnder() {
    local root="$1"
    local path err line shown
    local -A seen=()

    [[ -d "$root" ]] || return 0
    err="$(mktemp)" || return 0
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        [[ -n "${seen[$path]+x}" ]] && continue
        seen["$path"]=1
        printf '%s\n' "$path"
    done < <(find "$root" \( ! -readable -o \( -type d ! -executable \) \) -print 2>"$err")
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *"Permission denied"* ]] || continue
        shown="${line#find: }"
        shown="${shown#: Permission denied}"
        shown="${shown#\'}"
        shown="${shown%\'}"
        shown="${shown#\`}"
        shown="${shown%\`}"
        shown="${shown#: Permission denied}"
        [[ -n "$shown" ]] || continue
        [[ -n "${seen[$shown]+x}" ]] && continue
        seen["$shown"]=1
        printf '%s\n' "$shown"
    done < "$err"
    rm -f "$err"
}

# PackService <dest.tgz> <pack_root> <service_dir> <name>
# Packs pack_root/name into dest; service_dir is only used to count files.
PackService() {
    local dest="$1" pack_root="$2" service_dir="$3" name="$4"
    local verbose err count done_n tpid watcher=""
    verbose="$(mktemp)" || return 1
    err="$(mktemp)" || {
        rm -f "$verbose"
        return 1
    }
    count="$(find "$service_dir" -print 2>/dev/null | wc -l)"
    count="${count//[[:space:]]/}"
    [[ "$count" =~ ^[0-9]+$ && "$count" -gt 0 ]] || count=1
    if command -v stdbuf >/dev/null 2>&1; then
        stdbuf -oL tar -C "$pack_root" -czf "$dest" -v "$name" >"$verbose" 2>"$err" &
    else
        tar -C "$pack_root" -czf "$dest" -v "$name" >"$verbose" 2>"$err" &
    fi
    tpid=$!
    if [[ -t 2 ]]; then
        (
            while :; do
                done_n="$(wc -l < "$verbose" 2>/dev/null || echo 0)"
                done_n="${done_n//[[:space:]]/}"
                [[ "$done_n" =~ ^[0-9]+$ ]] || done_n=0
                ProgressBar packing "$done_n" "$count"
                sleep 0.1
            done
        ) &
        watcher=$!
    fi
    if ! wait "$tpid"; then
        if [[ -n "$watcher" ]]; then
            kill "$watcher" 2>/dev/null
            wait "$watcher" 2>/dev/null
        fi
        printf '\r\033[K' >&2
        Say bad "Could not pack $name."
        [[ -s "$err" ]] && cat "$err" >&2
        rm -f "$verbose" "$err"
        return 1
    fi
    if [[ -n "$watcher" ]]; then
        kill "$watcher" 2>/dev/null
        wait "$watcher" 2>/dev/null
        ProgressBar packing "$count" "$count"
        printf '\n' >&2
    fi
    rm -f "$verbose" "$err"
}

StreamFile() {
    local file="$1" label="$2"
    local total fifo reader line copy_status=0
    total="$(wc -c < "$file")"
    total="${total//[[:space:]]/}"
    [[ "$total" =~ ^[0-9]+$ && "$total" -gt 0 ]] || total=1
    if [[ ! -t 2 ]]; then
        cat "$file"
        return
    fi
    if dd if=/dev/null of=/dev/null count=0 status=progress >/dev/null 2>&1; then
        fifo="$(mktemp -u)" || {
            cat "$file"
            return
        }
        mkfifo "$fifo" || {
            cat "$file"
            return
        }
        (
            while IFS= read -r -d $'\r' line || [[ -n "$line" ]]; do
                [[ "$line" == *bytes* ]] || continue
                [[ "$line" =~ ([0-9]+) ]] || continue
                ProgressBar "$label" "${BASH_REMATCH[1]}" "$total"
            done <"$fifo"
        ) &
        reader=$!
        ProgressBar "$label" 0 "$total"
        LC_ALL=C dd if="$file" bs=1048576 status=progress 2>"$fifo"
        copy_status=$?
        wait "$reader"
        rm -f "$fifo"
        if [[ "$copy_status" -ne 0 ]]; then
            printf '\r\033[K' >&2
            return "$copy_status"
        fi
        ProgressBar "$label" "$total" "$total"
        printf '\n' >&2
        return 0
    fi
    if command -v pv >/dev/null 2>&1; then
        fifo="$(mktemp -u)" || {
            cat "$file"
            return
        }
        mkfifo "$fifo" || {
            cat "$file"
            return
        }
        (
            while IFS= read -r line; do
                line="${line//[[:space:]]/}"
                [[ "$line" =~ ^[0-9]+$ ]] || continue
                ProgressBar "$label" "$line" 100
            done <"$fifo"
        ) &
        reader=$!
        pv -n -s "$total" "$file" 2>"$fifo"
        copy_status=$?
        wait "$reader"
        rm -f "$fifo"
        if [[ "$copy_status" -ne 0 ]]; then
            printf '\r\033[K' >&2
            return "$copy_status"
        fi
        ProgressBar "$label" 100 100
        printf '\n' >&2
        return 0
    fi
    cat "$file"
}

Move() {
    local host file service_dir pack_root size answer remote_info script_path apps_path
    local errfile remote_cmd name line key sent run_state header archive status stopped_for_move=0
    local resolved loc archived_flag=0 rel shown
    local -a ssh_opts=(-T -o BatchMode=yes -o ConnectTimeout=20 -o GSSAPIAuthentication=no -o PreferredAuthentications=publickey)
    local -a env_lines=() missing=() skipped=() unreadable=()
    local -a var_names=()

    Banner "move"
    if ! ValidServiceName "$folder"; then
        Say bad "Move needs a service name."
        Say next "dc move plex root@other-host"
        exit 1
    fi
    host="${EXTRA_ARGS[0]:-}"
    if [[ -z "$host" || ${#EXTRA_ARGS[@]} -ne 1 ]] || ! MoveHostOk "$host"; then
        Say bad "Move needs one host."
        Say next "dc move plex hostname"
        Say next "dc move plex root@hostname"
        exit 1
    fi
    host="$(ResolveHost "$host")"
    if ! command -v ssh >/dev/null 2>&1; then
        Say bad "ssh is required."
        exit 1
    fi
    if ! resolved="$(ResolveServiceRoot "$folder")"; then
        Say bad "Service does not exist."
        exit 1
    fi
    service_dir="${resolved%%|*}"
    loc="${resolved##*|}"
    if [[ "$loc" == "archive" ]]; then
        archived_flag=1
        pack_root="$(ArchiveDir)"
    else
        pack_root="$APPS"
    fi
    if ! file="$(ServiceComposeFile "$service_dir")"; then
        Say bad "Service does not exist."
        exit 1
    fi
    Say info "Contacting $host."
    errfile="$(mktemp)" || exit 1
    remote_info="$(ssh "${ssh_opts[@]}" "$host" bash -s <<<"$(RemotePathProgram)" 2>"$errfile")" || {
        Say bad "Could not reach $host."
        [[ -s "$errfile" ]] && cat "$errfile" >&2
        rm -f "$errfile"
        exit 1
    }
    rm -f "$errfile"
    while IFS= read -r line; do
        case "$line" in
            script=*) script_path="${line#script=}" ;;
            apps=*) apps_path="${line#apps=}" ;;
        esac
    done <<< "$remote_info"
    if ! script_path="$(RemoteScriptPath "$script_path")"; then
        script_path=""
    fi
    if [[ -z "$script_path" || "$apps_path" == *$'\n'* || -z "$apps_path" ]]; then
        Say bad "The other host did not report its path."
        [[ -n "$remote_info" ]] && printf '%s\n' "$remote_info" >&2
        exit 1
    fi
    Say info "Measuring $folder."
    size="$(du -sh "$service_dir" 2>/dev/null | awk '{print $1}')"
    [[ -n "$size" ]] || size="unknown"
    while IFS= read -r name; do
        [[ -n "$name" ]] && var_names+=("$name")
    done < <(ComposeVarNames "$file")
    LoadEnvMap "$file"
    for name in "${var_names[@]}"; do
        line="${ENV_MAP_LINE[$name]:-}"
        if [[ -n "$line" ]]; then
            env_lines+=("$line")
        else
            missing+=("$name")
        fi
    done
    while IFS= read -r line; do
        [[ -n "$line" ]] && skipped+=("$line")
    done < <(SkippedMounts "$file" "$service_dir")

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        rel="$line"
        if [[ "$rel" == "$service_dir"/* ]]; then
            rel="${folder}/${rel#"$service_dir"/}"
        fi
        unreadable+=("$rel")
    done < <(UnreadableUnder "$service_dir")

    Say info "Folder size: $size"
    Say info "Destination: $host"
    Say info "Apps path: $apps_path"
    Say info "Script: $script_path"
    if [[ "$archived_flag" -eq 1 ]]; then
        Say info "Source: archived"
        Say info "Lands archived on the other host."
    else
        Say info "The other host pulls the image when the service is started."
    fi
    if [[ ${#skipped[@]} -gt 0 ]]; then
        Say warn "Outside mounts stay here:"
        printf '    %s\n' "${skipped[@]}"
    fi
    if [[ ${#env_lines[@]} -gt 0 ]]; then
        sent=""
        for line in "${env_lines[@]}"; do
            sent+="${line%%=*} "
        done
        Say info "Env keys: ${sent% }"
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        Say warn "No value here for: ${missing[*]}"
    fi
    if [[ ${#unreadable[@]} -gt 0 ]]; then
        Say bad "Cannot pack: ${#unreadable[@]} path(s) are not readable."
        shown=0
        for rel in "${unreadable[@]}"; do
            printf '    %s\n' "$rel"
            shown=$((shown + 1))
            if [[ "$shown" -ge 20 && "$shown" -lt ${#unreadable[@]} ]]; then
                Say info "… and $(( ${#unreadable[@]} - shown )) more"
                break
            fi
        done
        Say info "Fix ownership, then retry. Example:"
        Say info "sudo chown -R \"\$USER:\" $service_dir"
        exit 1
    fi
    answer="$(Ask "Move $folder to $host? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Keeping $folder here."
        return 0
    fi
    if [[ "$archived_flag" -eq 0 ]]; then
        run_state="$(ReturnStatus "$folder")"
        run_state="${run_state,,}"
        if [[ "$run_state" == *running* || "$run_state" == *restarting* || "$run_state" == *paused* ]]; then
            answer="$(Ask "Stop $folder before moving? [Y/n]")"
            if [[ -z "$answer" || "$answer" == [yY] ]]; then
                Say warn "Stopping $folder."
                if ! RunOneCompose "$file" stop; then
                    Say bad "Stop failed. This host was left unchanged."
                    exit 1
                fi
                stopped_for_move=1
            else
                Say warn "Copying while containers are running."
            fi
        fi
    fi

    header="$(mktemp)" || exit 1
    archive="$(mktemp)" || {
        rm -f "$header"
        exit 1
    }
    {
        printf 'COMPOSE-MOVE 2\n'
        printf 'service %s\n' "$folder"
        printf 'compose %s\n' "$(basename "$file")"
        printf 'archived %s\n' "$archived_flag"
        printf 'env %s\n' "${#env_lines[@]}"
        if [[ ${#env_lines[@]} -gt 0 ]]; then
            printf '%s\n' "${env_lines[@]}"
        fi
    } >"$header" || {
        Say bad "Could not pack $folder."
        rm -f "$header" "$archive"
        exit 1
    }
    if ! PackService "$archive" "$pack_root" "$service_dir" "$folder"; then
        rm -f "$header" "$archive"
        exit 1
    fi
    printf -v remote_cmd 'bash %q -a receive -s %q' "$script_path" "$folder"
    {
        cat "$header"
        StreamFile "$archive" sending
    } | ssh "${ssh_opts[@]}" "$host" "$remote_cmd"
    status=$?
    rm -f "$header" "$archive"
    if [[ "$status" -ne 0 ]]; then
        printf '\r\033[K' >&2
        Say bad "Move failed. The folder is still here."
        if [[ "$stopped_for_move" -eq 1 ]]; then
            Say warn "Starting $folder again."
            if RunOneCompose "$file" start; then
                Say ok "$folder is running."
            else
                Say bad "Could not start $folder."
            fi
        fi
        exit 1
    fi
    if [[ "$archived_flag" -eq 0 && -f "$APPS/$folder/$COMPOSE_FILE" ]]; then
        mv "$APPS/$folder/$COMPOSE_FILE" "$APPS/$folder/$COMPOSE_FILE_DISABLED"
        Say warn "Disabled $folder on this host."
    fi
    if [[ "$archived_flag" -eq 1 ]]; then
        Say ok "Moved $folder to $host. It is archived there."
        answer="$(Ask "Remove $folder from this archive? [y/N]")"
        if [[ "$answer" == [yY] ]]; then
            DeleteMovedService "$folder"
            return
        fi
        Say info "Kept the archived folder here."
        return 0
    fi
    Say ok "Moved $folder to $host. It is disabled there."
    answer="$(Ask "Remove $folder from this host? [y/N]")"
    if [[ "$answer" == [yY] ]]; then
        DeleteMovedService "$folder"
        return
    fi
    Say info "Kept the disabled folder here."
}

Receive() {
    local magic svc_line compose_line archived_line env_line compose_name env_count
    local line key added=0 i work archive arrived final_name dest_root archived_flag=0
    local -a env_lines=()

    if ! ValidServiceName "$folder"; then
        Say bad "Invalid service name."
        exit 1
    fi
    if [[ ! -d "$APPS" ]]; then
        Say bad "APPS directory does not exist."
        exit 1
    fi
    if [[ -e "$APPS/$folder" || -e "$(ArchiveDir)/$folder" ]]; then
        Say bad "Service already exists on this host."
        exit 1
    fi
    if [[ -n "${RECEIVE_STREAM:-}" ]]; then
        exec <"$RECEIVE_STREAM"
    fi
    IFS= read -r magic || exit 1
    [[ "$magic" == "COMPOSE-MOVE 2" ]] || {
        Say bad "Move stream was not recognized."
        Say info "Both hosts need a current compose.sh (COMPOSE-MOVE 2)."
        exit 1
    }
    IFS= read -r svc_line || exit 1
    IFS= read -r compose_line || exit 1
    IFS= read -r archived_line || exit 1
    IFS= read -r env_line || exit 1
    [[ "$svc_line" == "service $folder" ]] || {
        Say bad "Move stream service does not match."
        exit 1
    }
    [[ "$compose_line" == compose\ * ]] || {
        Say bad "Move stream was not recognized."
        exit 1
    }
    compose_name="${compose_line#compose }"
    [[ "$compose_name" != */* && "$compose_name" != *..* && "$compose_name" =~ ^[A-Za-z0-9._-]+$ ]] || {
        Say bad "Compose file name was refused."
        exit 1
    }
    [[ "$archived_line" =~ ^archived[[:space:]]+(0|1)$ ]] || {
        Say bad "Move stream was not recognized."
        exit 1
    }
    archived_flag="${BASH_REMATCH[1]}"
    [[ "$env_line" =~ ^env[[:space:]]+([0-9]+)$ ]] || {
        Say bad "Move stream was not recognized."
        exit 1
    }
    env_count="${BASH_REMATCH[1]}"
    if [[ "$env_count" -gt 500 ]]; then
        Say bad "Move stream listed too many env keys."
        exit 1
    fi
    for ((i=0; i<env_count; i++)); do
        IFS= read -r line || {
            Say bad "Move stream ended early."
            exit 1
        }
        [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || {
            Say bad "Move stream had a bad env line."
            exit 1
        }
        env_lines+=("$line")
    done
    work="$(mktemp -d)" || exit 1
    archive="$work/archive.tar.gz"
    if ! cat >"$archive"; then
        rm -rf "$work"
        Say bad "Move stream ended early."
        exit 1
    fi
    mkdir -p "$work/unpack"
    if ! TarMembersSafe "$archive" "$folder"; then
        rm -rf "$work"
        Say bad "Move archive was refused."
        exit 1
    fi
    if ! tar -xzf "$archive" -C "$work/unpack"; then
        rm -rf "$work"
        Say bad "Could not unpack the service."
        exit 1
    fi
    final_name="$COMPOSE_FILE_DISABLED"
    arrived="$work/unpack/$folder/$compose_name"
    if [[ -f "$arrived" && "$compose_name" != "$final_name" ]]; then
        mv -f "$arrived" "$work/unpack/$folder/$final_name"
    fi
    if [[ -f "$work/unpack/$folder/$COMPOSE_FILE" ]]; then
        mv -f "$work/unpack/$folder/$COMPOSE_FILE" "$work/unpack/$folder/$final_name"
    fi
    if [[ ! -f "$work/unpack/$folder/$final_name" ]]; then
        rm -rf "$work"
        Say bad "Compose file was not in the archive."
        exit 1
    fi
    if [[ -e "$APPS/$folder" || -e "$(ArchiveDir)/$folder" ]]; then
        rm -rf "$work"
        Say bad "Service already exists on this host."
        exit 1
    fi
    if [[ "$archived_flag" -eq 1 ]]; then
        dest_root="$(ArchiveDir)"
        mkdir -p "$dest_root" || {
            rm -rf "$work"
            Say bad "Could not create archive directory."
            exit 1
        }
    else
        dest_root="$APPS"
    fi
    if ! mv "$work/unpack/$folder" "$dest_root/$folder"; then
        rm -rf "$work"
        Say bad "Could not place the service folder."
        exit 1
    fi
    rm -rf "$work"
    if [[ ${#env_lines[@]} -gt 0 ]]; then
        for line in "${env_lines[@]}"; do
            key="${line%%=*}"
            if grep -qE "^[[:space:]]*${key}=" "$envFile"; then
                Say info "Kept $key."
                continue
            fi
            if [[ "$added" -eq 0 ]]; then
                printf '\n# moved service %s\n' "$folder" >>"$envFile"
            fi
            printf '%s\n' "$line" >>"$envFile"
            Say ok "Added $key."
            added=1
        done
    fi
    if [[ "$archived_flag" -eq 1 ]]; then
        Say ok "Received $folder. It is archived."
    else
        Say ok "Received $folder. It is disabled."
    fi
}

Exec() {
    local file svc s
    local -a svcs=()
    Banner "exec"
    if [[ -z "$folder" || "$folder" == "all" ]]; then
        Say bad "Exec needs a service name."
        exit 1
    fi
    if [[ ${#EXTRA_ARGS[@]} -eq 0 ]]; then
        Say bad "Exec needs a command."
        Say next "dc exec plex -- bash"
        exit 1
    fi
    RequireComposeFile "$APPS/$folder"
    if [[ "$SVC_ENABLED" -ne 1 ]]; then
        Say warn "Service is disabled."
        exit 1
    fi
    file="$SVC_COMPOSE"
    while IFS= read -r svc; do
        [[ -n "$svc" ]] && svcs+=("$svc")
    done < <(RunOneCompose "$file" config --services 2>/dev/null)
    # A disabled app is missing from config --services; do not fall back to
    # the only other app when the one named like the service is turned off.
    while IFS= read -r s; do
        if [[ -n "$s" && "${s,,}" == "$folder" ]]; then
            Say warn "$s is disabled in $folder."
            Say next "dc enable $folder $s"
            exit 1
        fi
    done < <(DisabledApps "$file")
    svc=""
    for s in "${svcs[@]}"; do
        if [[ "${s,,}" == "$folder" ]]; then
            svc="$s"
            break
        fi
    done
    if [[ -z "$svc" && ${#svcs[@]} -eq 1 ]]; then
        svc="${svcs[0]}"
    fi
    if [[ -z "$svc" && ${#svcs[@]} -eq 0 ]]; then
        svc="$folder"
    fi
    if [[ -z "$svc" ]]; then
        Say bad "Compose service name is missing."
        printf '    %s\n' "${svcs[@]}"
        exit 1
    fi
    if [[ -t 0 && -t 1 ]]; then
        RunOneCompose "$file" exec "$svc" "${EXTRA_ARGS[@]}"
        return
    fi
    if { : </dev/tty >/dev/tty; } 2>/dev/null; then
        RunOneCompose "$file" exec "$svc" "${EXTRA_ARGS[@]}" </dev/tty >/dev/tty 2>&1
        return
    fi
    RunOneCompose "$file" exec -T "$svc" "${EXTRA_ARGS[@]}"
}

Logs() {
    local arg follow=0
    Banner "logs"
    for arg in "${EXTRA_ARGS[@]}"; do
        case "$arg" in
            -f|--follow) follow=1 ;;
        esac
    done
    if [[ "$follow" -eq 1 && ( -z "$folder" || "$folder" == "all" ) ]]; then
        Say bad "Follow needs a service name."
        exit 1
    fi
    RunServices "$folder" logs "${EXTRA_ARGS[@]}"
}

EditFile() {
    local name="${1:-$folder}"
    if ! CheckFolderSuppliedNoExit "$name"; then
        Say bad "No service name supplied."
        exit 1
    fi
    if ! FindComposeFile "$APPS/$name"; then
        Say bad "Neither primary nor backup file exists."
        Say info "$APPS/$name/$COMPOSE_FILE"
        Say info "$APPS/$name/$COMPOSE_FILE_DISABLED"
        exit 1
    fi
    if [[ "$SVC_ENABLED" -eq 1 ]]; then
        Say ok "Using $SVC_COMPOSE"
    else
        Say warn "Primary file not found. Using $SVC_COMPOSE"
    fi
    Banner "edit $name"
    OpenEditor "$SVC_COMPOSE"
}

EditEnv() {
    local target answer

    Banner "env"
    if [[ -z "${folder:-}" || "$folder" == "all" ]]; then
        if [[ ! -f "$envFile" ]]; then
            Say bad "Env file does not exist: $envFile"
            exit 1
        fi
        Say ok "Using $envFile"
        OpenEditor "$envFile"
        return 0
    fi
    if ! ValidServiceName "$folder"; then
        Say bad "Env needs a service name."
        Say next "dc env"
        Say next "dc env plex"
        exit 1
    fi
    if [[ ! -d "$APPS/$folder" ]]; then
        Say bad "Service does not exist."
        exit 1
    fi
    target="$APPS/$folder/.env"
    if [[ -f "$target" ]]; then
        Say ok "Using $target"
    else
        answer="$(Ask "Create $folder/.env? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left $folder without an env file."
            return 0
        fi
        printf '# %s service env\n' "$folder" >"$target" || {
            Say bad "Could not create $target."
            exit 1
        }
        Say ok "Created $target"
    fi
    OpenEditor "$target"
}

OpenEditor() {
    local file="$1"
    local editor
    if command -v nano >/dev/null 2>&1; then
        editor="nano"
    elif command -v vim >/dev/null 2>&1; then
        editor="vim"
    else
        Say bad "nano or vim is required."
        exit 1
    fi
    if [[ -t 0 && -t 1 ]]; then
        "$editor" -- "$file"
        return
    fi
    if { : </dev/tty >/dev/tty; } 2>/dev/null; then
        "$editor" -- "$file" </dev/tty >/dev/tty 2>&1
        return
    fi
    Say bad "No terminal available for $editor."
    exit 1
}


Create() {
    local image content target
    Banner "create"
    if ! CheckFolderSuppliedNoExit "${1:-$folder}"; then
        folder="$(Ask "What should we name the service:")"
        folder="${folder,,}"
    fi
    if ! ValidServiceName "$folder"; then
        Say bad "Invalid service name."
        Say info "Use letters, numbers, dot, dash, or underscore."
        exit 1
    fi

    if [ ! -f "$STUB_FILE" ]; then
        Say bad "Stub file does not exist: $STUB_FILE"
        exit 1
    fi

    if [ -e "$APPS/$folder" ] || [ -e "$(ArchiveDir)/$folder" ]; then
        Say warn "Service already exists: $folder"
        exit 1
    fi

    image="$(Ask "Enter the container image:")"
    if [ -z "$image" ]; then
        Say bad "Image not supplied."
        exit 1
    fi
    if [[ ! "$image" =~ ^[A-Za-z0-9._/:@-]+$ ]]; then
        Say bad "Image name has unsupported characters."
        exit 1
    fi

    content="$(<"$STUB_FILE")"
    content="${content//"{{SERVICE}}"/"$folder"}"
    content="${content//"{{IMAGE}}"/"$image"}"
    target="$APPS/$folder/$COMPOSE_FILE_DISABLED"
    if ! mkdir -p "$APPS/$folder" || ! printf '%s\n' "$content" >"$target"; then
        Say bad "Could not create $folder."
        exit 1
    fi
    Say ok "Service created: $folder"
    Say warn "Disabled until you edit the compose file."
}

# Compose service keys already in the file (best-effort). Includes apps turned
# off with the disabled profile, which config --services leaves out.
ComposeServiceKeys() {
    local file="$1" key
    {
        if RunOneCompose "$file" --profile '*' config --services >/dev/null 2>&1; then
            RunOneCompose "$file" --profile '*' config --services 2>/dev/null
        else
            grep -E '^  [A-Za-z0-9._-]+:[[:space:]]*$' "$file" 2>/dev/null | sed -E 's/^  ([^:]+):.*/\1/'
        fi
        ComposeApps "$file"
    } | while IFS= read -r key; do
        [[ -n "$key" ]] && printf '%s\n' "$key"
    done | awk '!seen[$0]++'
}

# One app inside a service is turned off by adding the Compose profile
# "disabled" to it. A plain up never starts a service whose profile is not
# active, so the rest of the stack runs as usual.
#
# APP_PROFILE_AWK reads the services block of a compose file without a YAML
# parser (POSIX awk, keeps CRLF line endings). Run with -v mode=... -v app=...:
#   list     "app<TAB>1" for each app with the disabled profile, else "app<TAB>0"
#   deps     apps that point at app (depends_on, links, volumes_from, network_mode)
#   needs    disabled apps that app points at
#   disable  print the file with "disabled" added to app's profiles
#   enable   print the file with "disabled" removed from app's profiles
# Exit 2 app not found, 3 no services block, 4 nothing to change, 5 a layout it
# will not edit (flow block like "app: {}", alias, or a scalar profiles value).
read -r -d '' APP_PROFILE_AWK <<'AWK' || true
function ind(s) { match(s, /^ */); return RLENGTH }
function blank(s) { return s ~ /^[ \t]*(#.*)?$/ }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function unq(s) {
    s = trim(s)
    if (s ~ /^".*"$/ || s ~ /^'.*'$/) s = substr(s, 2, length(s) - 2)
    return s
}
function val(s) {
    sub(/[ \t]+#.*$/, "", s)
    s = trim(s)
    if (s ~ /^#/) s = ""
    return s
}
function keyof(s,   t) {
    t = s
    sub(/^ +/, "", t)
    KREST = ""
    if (match(t, /^"[^"]*"[ \t]*:/) || match(t, /^'[^']*'[ \t]*:/) || match(t, /^[A-Za-z0-9._-]+[ \t]*:/)) {
        KREST = substr(t, RLENGTH + 1)
        if (KREST != "" && KREST !~ /^[ \t]/) return ""
        t = substr(t, 1, RLENGTH - 1)
        return unq(t)
    }
    return ""
}
function flow(v,   p, inner, parts, i, n) {
    FN = 0
    FTAIL = ""
    v = trim(v)
    if (substr(v, 1, 1) != "[") return 0
    p = index(v, "]")
    if (!p) return 0
    inner = substr(v, 2, p - 2)
    FTAIL = substr(v, p + 1)
    n = split(inner, parts, ",")
    for (i = 1; i <= n; i++) if (trim(parts[i]) != "") FI[++FN] = trim(parts[i])
    return 1
}
function analyze(x,   a, b, i, d, v, t) {
    a = SL[x] + 1
    b = SL[x + 1] - 1
    PI = -1; PL = 0; PK = ""; PN = 0; DIS = 0; DISL = 0
    for (i = a; i <= b; i++) {
        if (blank(L[i])) continue
        d = ind(L[i])
        if (PI < 0) PI = d
        if (d != PI || keyof(L[i]) != "profiles") continue
        PL = i
        v = val(KREST)
        if (v == "") PK = "block"
        else if (flow(KREST)) {
            PK = "flow"
            for (t = 1; t <= FN; t++) if (unq(FI[t]) == "disabled") DIS = 1
        } else PK = "other"
        break
    }
    if (PK != "block") return
    for (i = PL + 1; i <= b; i++) {
        if (blank(L[i])) continue
        d = ind(L[i])
        t = trim(L[i])
        if (d < PI || (d == PI && substr(t, 1, 1) != "-")) break
        if (substr(t, 1, 1) != "-") continue
        PIT[++PN] = i
        if (unq(val(substr(t, 2))) == "disabled") { DIS = 1; DISL = i }
    }
}
function refname(t, k) {
    t = unq(val(t))
    if (k != "depends_on") sub(/:.*$/, "", t)
    return t
}
function refs(x, app,   a, b, i, j, d, dj, ci, k, v, t, pi) {
    a = SL[x] + 1
    b = SL[x + 1] - 1
    pi = -1
    for (i = a; i <= b; i++) {
        if (blank(L[i])) continue
        d = ind(L[i])
        if (pi < 0) pi = d
        if (d != pi) continue
        k = keyof(L[i])
        v = val(KREST)
        if (k == "network_mode") { if (unq(v) == "service:" app) return 1; continue }
        if (k != "depends_on" && k != "links" && k != "volumes_from") continue
        if (v != "") {
            if (flow(v)) for (j = 1; j <= FN; j++) if (refname(FI[j], k) == app) return 1
            continue
        }
        ci = -1
        for (j = i + 1; j <= b; j++) {
            if (blank(L[j])) continue
            dj = ind(L[j])
            t = trim(L[j])
            if (dj < pi || (dj == pi && substr(t, 1, 1) != "-")) break
            if (ci < 0) ci = dj
            if (dj != ci) continue
            if (substr(t, 1, 1) == "-") { if (refname(substr(t, 2), k) == app) return 1 }
            else if (keyof(L[j]) == app) return 1
        }
    }
    return 0
}
function sp(n,   s) { s = ""; while (n-- > 0) s = s " "; return s }
{
    s = $0
    if (sub(/\r$/, "", s)) CR = "\r"
    RAW[NR] = $0
    L[NR] = s
}
END {
    n = NR
    for (i = 1; i <= n; i++) if (L[i] ~ /^services[ \t]*:[ \t]*(#.*)?$/) break
    if (i > n) exit 3
    ns = 0; si = -1
    for (i = i + 1; i <= n; i++) {
        if (blank(L[i])) continue
        d = ind(L[i])
        if (si < 0) { if (d == 0) break; si = d }
        if (d < si) break
        if (d > si) continue
        k = keyof(L[i])
        if (k == "") exit 5
        ns++; SK[ns] = k; SL[ns] = i; SV[ns] = val(KREST)
    }
    SL[ns + 1] = i
    if (mode == "list") {
        for (x = 1; x <= ns; x++) { analyze(x); print SK[x] "\t" DIS }
        exit 0
    }
    T = 0
    for (x = 1; x <= ns; x++) if (SK[x] == app) { T = x; break }
    if (!T) exit 2
    if (mode == "deps") {
        for (x = 1; x <= ns; x++) if (x != T && refs(x, app)) print SK[x]
        exit 0
    }
    if (mode == "needs") {
        for (x = 1; x <= ns; x++) {
            if (x == T) continue
            analyze(x)
            if (DIS && refs(T, SK[x])) print SK[x]
        }
        exit 0
    }
    if (SV[T] != "" && SV[T] !~ /^&[^ \t]+$/) exit 5
    analyze(T)
    if (PK == "other") exit 5
    if (PI < 0) PI = si + si
    INS = 0; REP = 0; DEL1 = 0; DEL2 = 0
    if (PL) { p = index(L[PL], ":"); PRE = substr(L[PL], 1, p) }
    if (mode == "disable") {
        if (DIS) exit 4
        if (PK == "") { INS = SL[T]; INST = sp(PI) "profiles: [disabled]" }
        else if (PK == "flow") {
            t = ""
            for (j = 1; j <= FN; j++) t = t FI[j] ", "
            REP = PL; REPT = PRE " [" t "disabled]" FTAIL
        } else if (PN == 0) { REP = PL; REPT = PRE " [disabled]" }
        else { INS = PIT[PN]; INST = sp(ind(L[PIT[1]])) "- disabled" }
    } else if (mode == "enable") {
        if (!DIS) exit 4
        if (PK == "flow") {
            t = ""
            for (j = 1; j <= FN; j++) if (unq(FI[j]) != "disabled") t = t (t == "" ? "" : ", ") FI[j]
            if (t == "") DEL1 = PL
            else { REP = PL; REPT = PRE " [" t "]" FTAIL }
        } else {
            DEL1 = DISL
            if (PN == 1) DEL2 = PL
        }
    } else exit 6
    for (i = 1; i <= n; i++) {
        if (i == DEL1 || i == DEL2) continue
        if (i == REP) printf "%s%s\n", REPT, CR
        else print RAW[i]
        if (i == INS) printf "%s%s\n", INST, CR
    }
}
AWK

# AppProfile <mode> <app> <compose file>: run APP_PROFILE_AWK (modes above).
AppProfile() {
    awk -v mode="$1" -v app="$2" "$APP_PROFILE_AWK" "$3"
}

# ComposeApps <compose file>: every app key in the services block.
ComposeApps() {
    AppProfile list "" "$1" 2>/dev/null | cut -f1
}

# DisabledApps <compose file>: apps that have the disabled profile.
DisabledApps() {
    AppProfile list "" "$1" 2>/dev/null | awk -F'\t' '$2 == 1 { print $1 }'
}

# SetAppProfile <enable|disable> <compose file> <app>: add or remove the
# disabled profile in place (same inode, so owner and mode stay). When the file
# passed compose config before, the new one must pass too. Return 1 on failure.
SetAppProfile() {
    local mode="$1" file="$2" app="$3" tmp rc base
    base="$(basename "$file")"
    tmp="$(mktemp "$(dirname "$file")/.dc-app.XXXXXX")" || {
        Say bad "Could not create a temp file next to $base."
        return 1
    }
    AppProfile "$mode" "$app" "$file" >"$tmp" 2>/dev/null
    rc=$?
    case "$rc" in
        0) ;;
        4) rm -f -- "$tmp"; return 0 ;;
        2) rm -f -- "$tmp"; Say bad "No app named $app in $base."; return 1 ;;
        5)
            rm -f -- "$tmp"
            Say bad "Could not edit $app in $base: its block or profiles line is not plain YAML."
            Say info "Add or remove \"disabled\" in its profiles list by hand."
            return 1
            ;;
        *) rm -f -- "$tmp"; Say bad "Could not read the services in $base."; return 1 ;;
    esac
    # Every profile on: apps that point at a profiled or disabled app stay valid.
    if RunOneCompose "$file" --profile '*' config -q >/dev/null 2>&1 \
        && ! RunOneCompose "$tmp" --profile '*' config -q >/dev/null 2>&1; then
        rm -f -- "$tmp"
        Say bad "The edited $base did not pass compose config. Left it unchanged."
        return 1
    fi
    if ! cat -- "$tmp" >"$file"; then
        rm -f -- "$tmp"
        Say bad "Could not write $base."
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

# AppStillSelected <compose file> <app>: 0 when a plain up would still start
# app, e.g. COMPOSE_PROFILES turns on "disabled" or "*".
AppStillSelected() {
    local out
    out="$(RunOneCompose "$1" config --services 2>/dev/null)" || return 1
    grep -qxF -- "$2" <<<"$out"
}

# ToggleApp <enable|disable> <service> <app>: turn one app in a service on or off.
ToggleApp() {
    local action="$1" name="$2" app="$3" file enabled out rc a d found=0
    local -a apps=() on=() off=()
    if ! ValidServiceName "$name"; then
        Say bad "Name one service: dc $action <service> <app>"
        exit 1
    fi
    if [[ ! "$app" =~ ^[A-Za-z0-9._-]+$ ]]; then
        Say bad "Invalid app name."
        exit 1
    fi
    if [[ -d "$(ArchiveDir)/$name" && ! -d "$APPS/$name" ]]; then
        Say bad "Service is archived."
        Say next "dc unarchive $name"
        exit 1
    fi
    RequireComposeFile "$APPS/$name"
    file="$SVC_COMPOSE"
    enabled="$SVC_ENABLED"
    out="$(AppProfile list "" "$file" 2>/dev/null)"
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
        Say bad "Could not read the services in $(basename "$file")."
        exit 1
    fi
    while IFS=$'\t' read -r a d; do
        [[ -n "$a" ]] || continue
        apps+=("$a")
        [[ "$a" == "$app" ]] && found=1
        if [[ "$d" == 1 ]]; then off+=("$a"); else on+=("$a"); fi
    done <<<"$out"
    if [[ "$found" -eq 0 ]]; then
        Say bad "No app named $app in $name."
        [[ ${#apps[@]} -gt 0 ]] && Say info "Apps: ${apps[*]}"
        exit 1
    fi
    if [[ "$action" == "disable" ]]; then
        DisableApp "$name" "$file" "$enabled" "$app" "${#on[@]}" "${off[@]}"
    else
        EnableApp "$name" "$file" "$enabled" "$app" "${off[@]}"
    fi
}

# DisableApp <service> <file> <enabled 0|1> <app> <apps on> [apps off...]
DisableApp() {
    local name="$1" file="$2" enabled="$3" app="$4" on_count="$5" answer ids a
    local -a users=()
    shift 5
    for a in "$@"; do
        if [[ "$a" == "$app" ]]; then
            Say info "$app is already disabled in $name."
            return 0
        fi
    done
    Say warn "Disabling $app in $name"
    if [[ "$on_count" -le 1 ]]; then
        Say warn "$app is the last app still on in $name."
        answer="$(Ask "Disable the whole service instead? [y/N]")"
        if [[ "$answer" == [yY] ]]; then
            ToggleService disable "$name"
            return
        fi
        Say info "Left $app enabled."
        return 0
    fi
    while IFS= read -r a; do
        [[ -n "$a" ]] && users+=("$a")
    done < <(AppProfile deps "$app" "$file" 2>/dev/null)
    if [[ ${#users[@]} -gt 0 ]]; then
        Say warn "Used by: ${users[*]} (depends_on, links, volumes_from, or network_mode)."
        Say warn "dc up $name fails while they still point at $app."
        answer="$(Ask "Disable $app anyway? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left $app enabled."
            return 0
        fi
    fi
    if ! ids="$(RunOneCompose "$file" ps -a -q "$app" 2>/dev/null)"; then
        Say warn "Could not check for a $app container."
        ids=""
    fi
    if [[ -n "${ids//[[:space:]]/}" ]]; then
        answer="$(Ask "$app has a container. Stop and remove it? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left $app enabled so dc can still manage its container."
            return 0
        fi
        if ! RunOneCompose "$file" rm -s -f "$app"; then
            Say bad "Could not stop $app. Left it enabled."
            exit 1
        fi
        Say ok "Container removed."
    fi
    SetAppProfile disable "$file" "$app" || exit 1
    Say warn "Disabled $app in $name."
    if AppStillSelected "$file" "$app"; then
        Say warn "Compose still selects $app. Check COMPOSE_PROFILES in your env files."
    fi
    [[ "$enabled" -eq 1 ]] || Say info "The service itself is disabled too."
    Say next "dc enable $name $app"
}

# EnableApp <service> <file> <enabled 0|1> <app> [apps off...]
EnableApp() {
    local name="$1" file="$2" enabled="$3" app="$4" a is_off=0
    shift 4
    for a in "$@"; do
        [[ "$a" == "$app" ]] && is_off=1
    done
    if [[ "$is_off" -eq 0 ]]; then
        Say info "$app is already enabled in $name."
        return 0
    fi
    Say ok "Enabling $app in $name"
    SetAppProfile enable "$file" "$app" || exit 1
    Say ok "Enabled $app in $name."
    while IFS= read -r a; do
        [[ -n "$a" ]] || continue
        Say warn "$app needs $a, which is disabled."
        Say next "dc enable $name $a"
    done < <(AppProfile needs "$app" "$file" 2>/dev/null)
    if [[ "$enabled" -eq 1 ]]; then
        Say next "dc up $name"
    else
        Say info "The service itself is still disabled. dc enable $name"
    fi
}

# ConfirmNamedApps <compose file> <service> <verb> [args...]: Compose starts a
# service named on the command line even when its profile is off, so
# dc up media worker would start a disabled worker. Ask to enable it first.
ConfirmNamedApps() {
    local file="$1" name="$2" verb="$3" arg off answer
    shift 3
    case "$verb" in
        up|start|restart|create|run) ;;
        *) return 0 ;;
    esac
    off="$(DisabledApps "$file")"
    [[ -n "$off" ]] || return 0
    for arg in "$@"; do
        [[ "$arg" == -* ]] && continue
        grep -qxF -- "$arg" <<<"$off" || continue
        Say warn "$arg is disabled in $name."
        answer="$(Ask "Enable $arg and $verb? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left $arg disabled."
            exit 1
        fi
        SetAppProfile enable "$file" "$arg" || exit 1
        Say ok "Enabled $arg."
    done
}

# AddAppBlock <app key> <container name> <image> <port prefix> <folder>
# The compose service block dc add appends. Unused scans it too, so keys it
# needs are never reported as unused.
AddAppBlock() {
    local svc_key="$1" cname="$2" image="$3" port_prefix="$4" folder="$5"
    printf '\n'
    printf '  %s:\n' "$svc_key"
    printf '    container_name: %s\n' "$cname"
    printf '    hostname: %s\n' "$svc_key"
    printf '    image: %s\n' "$image"
    printf '    restart: unless-stopped\n'
    printf '    network_mode: bridge\n'
    printf '    ports:\n'
    printf '      - ${%s_PORT_80}:80\n' "$port_prefix"
    printf '    volumes:\n'
    printf '      - ${APPS}/%s/%s:/config\n' "$folder" "$svc_key"
    printf '      - ${TIME}\n'
    printf '    environment:\n'
    printf '      - PUID=${PUID}\n'
    printf '      - PGID=${PGID}\n'
    printf '      - TZ=${TZ}\n'
    printf '    logging:\n'
    printf '      driver: json-file\n'
    printf '      options:\n'
    printf '        max-file: ${DOCKERLOGGING_MAXFILE}\n'
    printf '        max-size: ${DOCKERLOGGING_MAXSIZE}\n'
}

Add() {
    local file svc_key image cname port_prefix answer existing
    local -a keys=()

    Banner "add"
    if ! ValidServiceName "${folder:-}"; then
        Say bad "Add needs a service folder name."
        Say next "dc add plex"
        exit 1
    fi
    if [[ -d "$(ArchiveDir)/$folder" && ! -d "$APPS/$folder" ]]; then
        Say bad "Service is archived."
        Say next "dc unarchive $folder"
        exit 1
    fi
    RequireComposeFile "$APPS/$folder"
    file="$SVC_COMPOSE"

    while IFS= read -r existing; do
        [[ -n "$existing" ]] && keys+=("$existing")
    done < <(ComposeServiceKeys "$file")
    if [[ ${#keys[@]} -gt 0 ]]; then
        Say info "Existing apps: ${keys[*]}"
    fi

    svc_key="$(Ask "New app key (compose service name):")"
    svc_key="${svc_key,,}"
    svc_key="${svc_key// /-}"
    if ! ValidServiceName "$svc_key"; then
        Say bad "Invalid app key."
        exit 1
    fi
    for existing in "${keys[@]}"; do
        if [[ "$existing" == "$svc_key" ]]; then
            Say bad "App key already exists: $svc_key"
            exit 1
        fi
    done

    image="$(Ask "Container image:")"
    if [[ -z "$image" ]]; then
        Say bad "Image not supplied."
        exit 1
    fi
    if [[ ! "$image" =~ ^[A-Za-z0-9._/:@-]+$ ]]; then
        Say bad "Image name has unsupported characters."
        exit 1
    fi

    cname="${folder}-${svc_key}"
    port_prefix="$(ServiceEnvPrefix "$svc_key")"
    Say info "Will append to $file"
    Say info "container_name: $cname"
    Say info "volume: \${APPS}/$folder/$svc_key"
    Say info "port env: ${port_prefix}_PORT_80"
    answer="$(Ask "Add $svc_key to $folder? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left $folder unchanged."
        return 0
    fi

    AddAppBlock "$svc_key" "$cname" "$image" "$port_prefix" "$folder" >>"$file" || {
        Say bad "Could not write $file."
        exit 1
    }
    Say ok "Added $svc_key to $folder."
    Say next "dc envs $folder fill"
    Say next "dc edit $folder"
    if [[ -f "$APPS/$folder/$COMPOSE_FILE" ]]; then
        answer="$(Ask "Run up for $folder now? [y/N]")"
        if [[ "$answer" == [yY] ]]; then
            RunOneCompose "$file" up -d || exit 1
        fi
    else
        Say warn "Service is disabled. dc enable $folder"
    fi
}

# ---------------------------------------------------------------------------
# import: a pasted docker run command or compose file becomes a new service.
#
# Both kinds end up as compose text. A docker run command is first turned into
# a plain one-app compose file (ImportRunCompose). ImportRewrite then puts any
# compose file into the house layout: names from the folder, bind mounts under
# ${APPS}, every published port and env value moved into the new folder's own .env as
# FOLDER_ keys, next free ports, and the stub's restart/TZ/TIME/logging lines.
# ---------------------------------------------------------------------------

IMPORT_EDITOR_HEADER='# Paste a docker run command or a compose file below this line, then save and quit.'
IMPORT_TMP=""
IMPORT_TEXT=""
IMPORT_TRAILING=""
IMPORT_TOKENS=()
IMPORT_OUT=()
IMPORT_LOG=()
IMPORT_ENV_ORDER=()
IMPORT_APPS=()
IMPORT_FLOOR=5000
declare -A IMPORT_ENV_VAL=() IMPORT_KNOWN=() IMPORT_TAKEN=() IMPORT_DIRS=() IMPORT_USED=() IMPORT_HOSTNET=()

# True when a line starts a docker run command (an optional "$ " prompt and
# sudo are allowed in front).
ImportIsRun() {
    local re='^[[:space:]]*(\$[[:space:]]+)?(sudo[[:space:]]+)?docker[[:space:]]+(container[[:space:]]+)?run([[:space:]]|$)'
    [[ "$1" =~ $re ]]
}

# First line of $1 that is not blank or a comment.
ImportFirstLine() {
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
        printf '%s' "$line"
        return 0
    done <<<"$1"
}

ImportReadEditor() {
    local tmp="$IMPORT_TMP/paste.txt"
    printf '%s\n\n' "$IMPORT_EDITOR_HEADER" >"$tmp" || exit 1
    OpenEditor "$tmp"
    IMPORT_TEXT="$(grep -vxF -- "$IMPORT_EDITOR_HEADER" "$tmp" || true)"
}

# Fills IMPORT_TEXT. Piped stdin is read whole. On a terminal, a docker run
# paste ends at its first line without a trailing backslash, and a compose
# paste ends at Ctrl-D or a line with only a dot. Enter on the first line opens
# the editor instead, which has no terminal line-length limit.
ImportRead() {
    IMPORT_TEXT=""
    if [[ ! -t 0 ]]; then
        IMPORT_TEXT="$(cat)"
        [[ -n "${IMPORT_TEXT//[[:space:]]/}" ]] && return 0
        IMPORT_TEXT=""
    fi
    [[ "${COMPOSE_NONINTERACTIVE:-0}" == 1 ]] && return 0
    if { : </dev/tty; } 2>/dev/null; then
        exec 3</dev/tty
    elif [[ -t 0 ]]; then
        exec 3<&0
    else
        return 0
    fi
    Say info "Paste a docker run command or a compose file."
    Say info "docker run ends by itself. End a compose file with Ctrl-D or a line with only a dot."
    Say info "Press Enter first to paste in the editor instead."
    printf '\n' >&2
    ImportReadPaste
    exec 3<&-
}

# Reads the paste from fd 3 (the terminal) into IMPORT_TEXT. One open fd for
# the whole paste, so lines are read in order.
ImportReadPaste() {
    local line mode="" trimmed
    while true; do
        # Ctrl-D ends the paste; keep a last line typed without Enter.
        if ! IFS= read -r -u 3 line; then
            [[ -n "$line" ]] && IMPORT_TEXT+="${line%$'\r'}"$'\n'
            break
        fi
        line="${line%$'\r'}"
        if [[ -z "$mode" ]]; then
            if [[ -z "${line//[[:space:]]/}" ]]; then
                if [[ -z "$IMPORT_TEXT" ]]; then
                    ImportReadEditor
                    return 0
                fi
                continue
            fi
            if [[ ! "$line" =~ ^[[:space:]]*# ]]; then
                if ImportIsRun "$line"; then
                    mode="run"
                else
                    mode="compose"
                fi
            fi
        fi
        if [[ "$mode" == "compose" && "$line" == "." ]]; then
            break
        fi
        IMPORT_TEXT+="$line"$'\n'
        if [[ "$mode" == "run" ]]; then
            trimmed="${line%"${line##*[![:space:]]}"}"
            [[ "$trimmed" == *\\ ]] || break
        fi
    done
    # Drop anything left over from the paste so the next question does not
    # read it as an answer.
    while IFS= read -r -t 0.3 -u 3 line; do :; done 2>/dev/null
    printf '\n' >&2
}

# Splits $1 into IMPORT_TOKENS the way a shell would, without running it.
# Quotes group words, backslash-newline joins lines, # at a word start begins
# a comment, and an unquoted ; & or | ends the command (the rest goes in
# IMPORT_TRAILING). A literal $ (single quotes or \$) becomes $$ so Compose
# keeps it literal; $VAR stays a variable. Return 1 on an unclosed quote.
ImportSkipBackticks() {
    # Called from ImportTokenize: reads and moves its s, i, and n. A `...`
    # substitution adds nothing; one that is not just a comment is noted.
    local j body
    for ((j = i + 1; j < n; j++)); do
        [[ "${s:j:1}" == '`' ]] && break
    done
    body="${s:i+1:j-i-1}"
    body="${body#"${body%%[![:space:]]*}"}"
    if [[ -n "$body" && "$body" != \#* ]]; then
        IMPORT_LOG+=("warn"$'\t'"Dropped a command substitution: \`$body\`")
    fi
    i=$j
}

ImportTokenize() {
    local LC_ALL=C
    local s="" line i n c nc q="" word="" have=0
    IMPORT_TOKENS=()
    IMPORT_TRAILING=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="${line%"${line##*[![:space:]]}"}"
        s+="$line"$'\n'
    done <<<"$1"
    n=${#s}
    for ((i = 0; i < n; i++)); do
        c="${s:i:1}"
        if [[ "$q" == "'" ]]; then
            case "$c" in
                "'") q="" ;;
                '$') word+='$$' ;;
                *) word+="$c" ;;
            esac
            continue
        fi
        if [[ "$q" == '"' ]]; then
            case "$c" in
                '"') q="" ;;
                '\')
                    nc="${s:i+1:1}"
                    case "$nc" in
                        '$') word+='$$'; i=$((i + 1)) ;;
                        '"'|'\'|'`') word+="$nc"; i=$((i + 1)) ;;
                        $'\n') i=$((i + 1)) ;;
                        *) word+='\' ;;
                    esac
                    ;;
                '`') ImportSkipBackticks ;;
                *) word+="$c" ;;
            esac
            continue
        fi
        case "$c" in
            "'"|'"')
                q="$c"
                have=1
                ;;
            '`')
                # linuxserver.io docs mark lines with `#optional`: a command
                # substitution that holds only a comment, so it adds nothing.
                ImportSkipBackticks
                ;;
            '\')
                i=$((i + 1))
                nc="${s:i:1}"
                [[ "$nc" == $'\n' ]] && continue
                [[ "$nc" == '$' ]] && nc='$$'
                word+="$nc"
                have=1
                ;;
            ' '|$'\t'|$'\n')
                if [[ "$have" -eq 1 ]]; then
                    IMPORT_TOKENS+=("$word")
                    word=""
                    have=0
                fi
                ;;
            '#')
                if [[ "$have" -eq 1 ]]; then
                    word+="$c"
                else
                    while (( i + 1 < n )) && [[ "${s:i+1:1}" != $'\n' ]]; do
                        i=$((i + 1))
                    done
                fi
                ;;
            ';'|'&'|'|')
                IMPORT_TRAILING="${s:i}"
                IMPORT_TRAILING="${IMPORT_TRAILING//$'\n'/ }"
                IMPORT_TRAILING="${IMPORT_TRAILING%"${IMPORT_TRAILING##*[![:space:]]}"}"
                break
                ;;
            *)
                word+="$c"
                have=1
                ;;
        esac
    done
    [[ -z "$q" ]] || return 1
    [[ "$have" -eq 1 ]] && IMPORT_TOKENS+=("$word")
    return 0
}

# docker run flags that take no value.
ImportBoolFlag() {
    case "$1" in
        -d|-i|-t|-P|-q|--detach|--interactive|--tty|--rm|--privileged|--init|--read-only|--publish-all|--no-healthcheck|--oom-kill-disable|--quiet|--help|--sig-proxy|--disable-content-trust|--use-api-socket)
            return 0
            ;;
    esac
    return 1
}

# A YAML double-quoted scalar.
ImportQ() {
    local v="$1"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    printf '"%s"' "$v"
}

# The parsed docker run command.
RUN_NAME=""
RUN_IMAGE=""
RUN_GPUS=""
RUN_CMD=()
RUN_LIST=()
RUN_NETS=()
RUN_NOTES=()
declare -A RUN_ONE=() RUN_HC=()

# --mount type=bind,source=/a,target=/b[,readonly] → a short volume entry.
ImportRunMount() {
    local spec="$1" part k v type="volume" src="" dst="" ro=""
    local -a parts=()
    IFS=',' read -ra parts <<<"$spec"
    for part in "${parts[@]}"; do
        k="${part%%=*}"
        v=""
        [[ "$part" == *=* ]] && v="${part#*=}"
        case "$k" in
            type) type="$v" ;;
            source|src) src="$v" ;;
            target|destination|dst) dst="$v" ;;
            readonly|ro) [[ -z "$v" || "$v" == true || "$v" == 1 ]] && ro=":ro" ;;
        esac
    done
    if [[ -z "$dst" ]]; then
        RUN_NOTES+=("--mount $spec")
        return 0
    fi
    case "$type" in
        bind|volume)
            if [[ -n "$src" ]]; then
                RUN_LIST+=("volumes"$'\t'"$src:$dst$ro")
            else
                RUN_LIST+=("volumes"$'\t'"$dst")
            fi
            ;;
        tmpfs) RUN_LIST+=("tmpfs"$'\t'"$dst") ;;
        *) RUN_NOTES+=("--mount $spec") ;;
    esac
}

ImportRunFlag() {
    local flag="$1" val="$2"
    case "$flag" in
        -d|--detach|-q|--quiet|--help|--rm|--sig-proxy|--disable-content-trust) ;;
        -i|--interactive) RUN_ONE[stdin_open]=true ;;
        -t|--tty) RUN_ONE[tty]=true ;;
        --privileged) RUN_ONE[privileged]=true ;;
        --init) RUN_ONE[init]=true ;;
        --read-only) RUN_ONE[read_only]=true ;;
        --name) RUN_NAME="$val" ;;
        -p|--publish) RUN_LIST+=("ports"$'\t'"$val") ;;
        -v|--volume) RUN_LIST+=("volumes"$'\t'"$val") ;;
        --mount) ImportRunMount "$val" ;;
        -e|--env) RUN_LIST+=("environment"$'\t'"$val") ;;
        --env-file) RUN_LIST+=("env_file"$'\t'"$val") ;;
        --device) RUN_LIST+=("devices"$'\t'"$val") ;;
        --cap-add) RUN_LIST+=("cap_add"$'\t'"$val") ;;
        --cap-drop) RUN_LIST+=("cap_drop"$'\t'"$val") ;;
        -l|--label) RUN_LIST+=("labels"$'\t'"$val") ;;
        --add-host) RUN_LIST+=("extra_hosts"$'\t'"$val") ;;
        --dns) RUN_LIST+=("dns"$'\t'"$val") ;;
        --dns-search) RUN_LIST+=("dns_search"$'\t'"$val") ;;
        --dns-option|--dns-opt) RUN_LIST+=("dns_opt"$'\t'"$val") ;;
        --tmpfs) RUN_LIST+=("tmpfs"$'\t'"$val") ;;
        --security-opt) RUN_LIST+=("security_opt"$'\t'"$val") ;;
        --sysctl) RUN_LIST+=("sysctls"$'\t'"$val") ;;
        --group-add) RUN_LIST+=("group_add"$'\t'"$val") ;;
        --expose) RUN_LIST+=("expose"$'\t'"$val") ;;
        --ulimit) RUN_LIST+=("ulimits"$'\t'"$val") ;;
        --network|--net) RUN_NETS+=("$val") ;;
        --gpus) RUN_GPUS="$val" ;;
        --restart) RUN_ONE[restart]="$val" ;;
        -h|--hostname) RUN_ONE[hostname]="$val" ;;
        -u|--user) RUN_ONE[user]="$val" ;;
        -w|--workdir) RUN_ONE[working_dir]="$val" ;;
        --entrypoint) RUN_ONE[entrypoint]="$val" ;;
        --shm-size) RUN_ONE[shm_size]="$val" ;;
        --runtime) RUN_ONE[runtime]="$val" ;;
        --platform) RUN_ONE[platform]="$val" ;;
        --pull) RUN_ONE[pull_policy]="$val" ;;
        -m|--memory) RUN_ONE[mem_limit]="$val" ;;
        --memory-reservation) RUN_ONE[mem_reservation]="$val" ;;
        --memory-swap) RUN_ONE[memswap_limit]="$val" ;;
        --cpus) RUN_ONE[cpus]="$val" ;;
        -c|--cpu-shares) RUN_ONE[cpu_shares]="$val" ;;
        --cpuset-cpus) RUN_ONE[cpuset]="$val" ;;
        --pid) RUN_ONE[pid]="$val" ;;
        --ipc) RUN_ONE[ipc]="$val" ;;
        --uts) RUN_ONE[uts]="$val" ;;
        --userns) RUN_ONE[userns_mode]="$val" ;;
        --cgroupns) RUN_ONE[cgroup]="$val" ;;
        --cgroup-parent) RUN_ONE[cgroup_parent]="$val" ;;
        --stop-signal) RUN_ONE[stop_signal]="$val" ;;
        --stop-timeout) RUN_ONE[stop_grace_period]="${val}s" ;;
        --mac-address) RUN_ONE[mac_address]="$val" ;;
        --domainname) RUN_ONE[domainname]="$val" ;;
        --oom-score-adj) RUN_ONE[oom_score_adj]="$val" ;;
        --pids-limit) RUN_ONE[pids_limit]="$val" ;;
        --isolation) RUN_ONE[isolation]="$val" ;;
        --health-cmd) RUN_HC[test]="$val" ;;
        --health-interval) RUN_HC[interval]="$val" ;;
        --health-timeout) RUN_HC[timeout]="$val" ;;
        --health-retries) RUN_HC[retries]="$val" ;;
        --health-start-period) RUN_HC[start_period]="$val" ;;
        --no-healthcheck) RUN_HC[disable]=true ;;
        --log-driver|--log-opt) IMPORT_LOG+=("warn"$'\t'"Dropped $flag $val; the house logging block is used.") ;;
        *) RUN_NOTES+=("$flag${val:+ $val}") ;;
    esac
}

# IMPORT_TOKENS → RUN_* fields. Return 1 when there is no image.
ImportParseRun() {
    local -a t=("${IMPORT_TOKENS[@]}")
    local i=0 n=${#IMPORT_TOKENS[@]} tok flag val hasval j ch rest
    RUN_NAME="" RUN_IMAGE="" RUN_GPUS=""
    RUN_CMD=() RUN_LIST=() RUN_NETS=() RUN_NOTES=()
    RUN_ONE=() RUN_HC=()

    [[ "${t[i]:-}" == '$$' || "${t[i]:-}" == '$' ]] && i=$((i + 1))
    [[ "${t[i]:-}" == "sudo" ]] && i=$((i + 1))
    [[ "${t[i]:-}" == "docker" ]] && i=$((i + 1))
    [[ "${t[i]:-}" == "container" ]] && i=$((i + 1))
    [[ "${t[i]:-}" == "run" ]] && i=$((i + 1))
    while (( i < n )); do
        tok="${t[i]}"
        if [[ -n "$RUN_IMAGE" ]]; then
            RUN_CMD+=("$tok")
            i=$((i + 1))
            continue
        fi
        if [[ "$tok" == "--" ]]; then
            i=$((i + 1))
            RUN_IMAGE="${t[i]:-}"
            i=$((i + 1))
            continue
        fi
        if [[ "$tok" != -* || "$tok" == "-" ]]; then
            RUN_IMAGE="$tok"
            i=$((i + 1))
            continue
        fi
        val=""
        hasval=0
        if [[ "$tok" == --*=* ]]; then
            flag="${tok%%=*}"
            val="${tok#*=}"
            hasval=1
        elif [[ "$tok" == --* ]]; then
            flag="$tok"
        else
            flag="${tok:0:2}"
            if ImportBoolFlag "$flag"; then
                # A cluster like -dit or -dp 80:80: bool letters, then maybe
                # one value flag whose value is the rest or the next word.
                rest="${tok:1}"
                for ((j = 0; j < ${#rest}; j++)); do
                    ch="-${rest:j:1}"
                    if ImportBoolFlag "$ch"; then
                        ImportRunFlag "$ch" ""
                        continue
                    fi
                    val="${rest:j+1}"
                    if [[ -z "$val" ]]; then
                        i=$((i + 1))
                        val="${t[i]:-}"
                    fi
                    ImportRunFlag "$ch" "$val"
                    break
                done
                i=$((i + 1))
                continue
            fi
            if (( ${#tok} > 2 )); then
                val="${tok:2}"
                [[ "$val" == =* ]] && val="${val:1}"
                hasval=1
            fi
        fi
        if ImportBoolFlag "$flag"; then
            if [[ "$hasval" -eq 0 || "$val" == true || "$val" == 1 ]]; then
                ImportRunFlag "$flag" ""
            fi
            i=$((i + 1))
            continue
        fi
        if [[ "$hasval" -eq 0 ]]; then
            i=$((i + 1))
            if (( i >= n )); then
                Say bad "$flag needs a value."
                return 1
            fi
            val="${t[i]}"
        fi
        ImportRunFlag "$flag" "$val"
        i=$((i + 1))
    done
    if [[ -z "$RUN_IMAGE" ]]; then
        Say bad "No image found in the docker run command."
        return 1
    fi
    return 0
}

# Prints the parsed docker run command as a plain one-app compose file.
ImportRunCompose() {
    local key line k v seen="" first net soft hard ids id
    local -a keys=()
    printf 'services:\n  app:\n'
    printf '    image: %s\n' "$(ImportQ "$RUN_IMAGE")"
    if [[ ${#RUN_NETS[@]} -gt 0 ]]; then
        case "${RUN_NETS[0]}" in
            host|bridge|none|container:*|service:*)
                printf '    network_mode: %s\n' "$(ImportQ "${RUN_NETS[0]}")"
                [[ ${#RUN_NETS[@]} -gt 1 ]] && IMPORT_LOG+=("warn"$'\t'"Only the first --network was kept: ${RUN_NETS[0]}")
                ;;
            *)
                printf '    networks:\n'
                for net in "${RUN_NETS[@]}"; do
                    printf '      - %s\n' "$(ImportQ "$net")"
                done
                ;;
        esac
    fi
    for k in hostname restart user working_dir entrypoint shm_size runtime platform pull_policy \
        mem_limit mem_reservation memswap_limit cpus cpu_shares cpuset pid ipc uts userns_mode \
        cgroup cgroup_parent stop_signal stop_grace_period mac_address domainname oom_score_adj \
        pids_limit isolation stdin_open tty privileged init read_only; do
        [[ -n "${RUN_ONE[$k]+x}" ]] || continue
        v="${RUN_ONE[$k]}"
        case "$k" in
            stdin_open|tty|privileged|init|read_only) printf '    %s: true\n' "$k" ;;
            cpus|cpu_shares|oom_score_adj|pids_limit)
                if [[ "$v" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
                    printf '    %s: %s\n' "$k" "$v"
                else
                    printf '    %s: %s\n' "$k" "$(ImportQ "$v")"
                fi
                ;;
            entrypoint) printf '    entrypoint: [%s]\n' "$(ImportQ "$v")" ;;
            *) printf '    %s: %s\n' "$k" "$(ImportQ "$v")" ;;
        esac
    done
    # List keys in the order they first appear.
    for line in "${RUN_LIST[@]}"; do
        key="${line%%$'\t'*}"
        [[ " $seen " == *" $key "* ]] && continue
        seen+=" $key"
        keys+=("$key")
    done
    for key in "${keys[@]}"; do
        printf '    %s:\n' "$key"
        for line in "${RUN_LIST[@]}"; do
            [[ "${line%%$'\t'*}" == "$key" ]] || continue
            v="${line#*$'\t'}"
            if [[ "$key" == "ulimits" ]]; then
                k="${v%%=*}"
                v="${v#*=}"
                if [[ "$v" == *:* ]]; then
                    soft="${v%%:*}"
                    hard="${v#*:}"
                    printf '      %s:\n        soft: %s\n        hard: %s\n' "$k" "$soft" "$hard"
                else
                    printf '      %s: %s\n' "$k" "$v"
                fi
                continue
            fi
            printf '      - %s\n' "$(ImportQ "$v")"
        done
    done
    if [[ ${#RUN_HC[@]} -gt 0 ]]; then
        printf '    healthcheck:\n'
        [[ -n "${RUN_HC[disable]:-}" ]] && printf '      disable: true\n'
        [[ -n "${RUN_HC[test]:-}" ]] && printf '      test: ["CMD-SHELL", %s]\n' "$(ImportQ "${RUN_HC[test]}")"
        for k in interval timeout start_period; do
            [[ -n "${RUN_HC[$k]:-}" ]] && printf '      %s: %s\n' "$k" "$(ImportQ "${RUN_HC[$k]}")"
        done
        [[ -n "${RUN_HC[retries]:-}" ]] && printf '      retries: %s\n' "${RUN_HC[retries]}"
    fi
    if [[ -n "$RUN_GPUS" ]]; then
        v="${RUN_GPUS//\"/}"
        v="${v//\'/}"
        printf '    deploy:\n      resources:\n        reservations:\n          devices:\n'
        printf '            - driver: nvidia\n'
        if [[ "$v" == all ]]; then
            printf '              count: all\n'
        elif [[ "$v" =~ ^[0-9]+$ ]]; then
            printf '              count: %s\n' "$v"
        elif [[ "$v" == device=* ]]; then
            ids=""
            IFS=',' read -ra keys <<<"${v#device=}"
            for id in "${keys[@]}"; do
                ids+="${ids:+, }$(ImportQ "$id")"
            done
            printf '              device_ids: [%s]\n' "$ids"
        else
            printf '              count: all\n'
            IMPORT_LOG+=("warn"$'\t'"--gpus $RUN_GPUS was read as all GPUs.")
        fi
        printf '              capabilities: [gpu]\n'
    fi
    if [[ ${#RUN_CMD[@]} -gt 0 ]]; then
        first=1
        printf '    command: ['
        for v in "${RUN_CMD[@]}"; do
            [[ "$first" -eq 1 ]] || printf ', '
            first=0
            printf '%s' "$(ImportQ "$v")"
        done
        printf ']\n'
    fi
    for v in "${RUN_NOTES[@]}"; do
        printf '    # unhandled docker run flag: %s\n' "$v"
        IMPORT_LOG+=("warn"$'\t'"Not converted, left as a comment: $v")
    done
    if [[ ${#RUN_NETS[@]} -gt 0 ]]; then
        case "${RUN_NETS[0]}" in
            host|bridge|none|container:*|service:*) ;;
            *)
                printf 'networks:\n'
                for net in "${RUN_NETS[@]}"; do
                    printf '  %s:\n    external: true\n' "$net"
                done
                ;;
        esac
    fi
}

# Env key text: upper case, anything but letters, digits, and _ becomes _.
ImportEnvName() {
    local n="${1^^}"
    n="${n//[^A-Z0-9_]/_}"
    [[ "$n" =~ ^[0-9] ]] && n="_$n"
    printf '%s' "$n"
}

# Sets UKEY to $1, or $1_2, $1_3, ... when an env file or this import already
# has that key, and claims it.
ImportUniqueKey() {
    local base="$1" n=2
    UKEY="$base"
    while [[ -n "${IMPORT_KNOWN[$UKEY]+x}" || -n "${IMPORT_TAKEN[$UKEY]+x}" ]]; do
        UKEY="${base}_$n"
        n=$((n + 1))
    done
    IMPORT_TAKEN["$UKEY"]=1
}

ImportSetEnv() {
    IMPORT_ENV_ORDER+=("$1")
    IMPORT_ENV_VAL["$1"]="$2"
}

# Strip YAML quotes from a whole scalar. Sets UQ.
ImportUnquote() {
    local v="$1" out="" i c
    if [[ ${#v} -ge 2 && "${v:0:1}" == '"' && "${v: -1}" == '"' ]]; then
        v="${v:1:${#v}-2}"
        for ((i = 0; i < ${#v}; i++)); do
            c="${v:i:1}"
            if [[ "$c" == '\' ]]; then
                i=$((i + 1))
                c="${v:i:1}"
                case "$c" in
                    n) c=$'\n' ;;
                    t) c=$'\t' ;;
                esac
            fi
            out+="$c"
        done
        UQ="$out"
        return 0
    fi
    if [[ ${#v} -ge 2 && "${v:0:1}" == "'" && "${v: -1}" == "'" ]]; then
        v="${v:1:${#v}-2}"
        UQ="${v//\'\'/\'}"
        return 0
    fi
    UQ="$v"
}

# A YAML scalar that may be quoted and may have a trailing comment. Sets SC
# to the value without quotes, and SC_TAIL to the comment text (with its
# leading space), or empty.
ImportScalar() {
    local v="$1" i q
    v="${v#"${v%%[![:space:]]*}"}"
    SC_TAIL=""
    q="${v:0:1}"
    if [[ "$q" == '"' || "$q" == "'" ]]; then
        for ((i = 1; i < ${#v}; i++)); do
            if [[ "$q" == '"' && "${v:i:1}" == '\' ]]; then
                i=$((i + 1))
                continue
            fi
            if [[ "${v:i:1}" == "$q" ]]; then
                if [[ "$q" == "'" && "${v:i+1:1}" == "'" ]]; then
                    i=$((i + 1))
                    continue
                fi
                break
            fi
        done
        SC_TAIL="${v:i+1}"
        [[ "$SC_TAIL" =~ ^[[:space:]]*$ ]] && SC_TAIL=""
        ImportUnquote "${v:0:i+1}"
        SC="$UQ"
        return 0
    fi
    if [[ "$v" =~ [[:space:]]# ]]; then
        SC_TAIL=" ${v#*"${BASH_REMATCH[0]}"}"
        SC_TAIL=" #${SC_TAIL# }"
        v="${v%%"${BASH_REMATCH[0]}"*}"
    elif [[ "$v" == \#* ]]; then
        SC_TAIL=" $v"
        v=""
    fi
    SC="${v%"${v##*[![:space:]]}"}"
}

# ImportPort <app> <prefix> <spec>: give a published port the next free host
# port and an env key. Sets PORT_NEW to the new spec and PORT_KEY, or leaves
# PORT_NEW empty to keep the entry as it is.
ImportPort() {
    local app="$1" prefix="$2" spec="$3" proto="" body ip="" host="" ctr colons key
    PORT_NEW=""
    PORT_KEY=""
    [[ "$spec" == *'$'* ]] && return 0
    body="$spec"
    if [[ "$body" == */* ]]; then
        proto="${body##*/}"
        body="${body%/*}"
    fi
    if [[ "$body" == *[* ]]; then
        IMPORT_LOG+=("warn"$'\t'"$app: IPv6 port kept as is: $spec")
        return 0
    fi
    colons="${body//[^:]/}"
    case "${#colons}" in
        0) ctr="$body" ;;
        1) host="${body%%:*}"; ctr="${body#*:}" ;;
        2) ip="${body%%:*}"; body="${body#*:}"; host="${body%%:*}"; ctr="${body#*:}" ;;
        *)
            IMPORT_LOG+=("warn"$'\t'"$app: port kept as is: $spec")
            return 0
            ;;
    esac
    if [[ "$ctr" == *-* || "$host" == *-* ]]; then
        IMPORT_LOG+=("warn"$'\t'"$app: port range kept as is: $spec")
        return 0
    fi
    [[ "$ctr" =~ ^[0-9]+$ ]] || return 0
    key="${prefix}_PORT_${ctr}"
    [[ -n "$proto" && "${proto,,}" != "tcp" ]] && key+="_${proto^^}"
    ImportUniqueKey "$key"
    key="$UKEY"
    if ! TakeFreePort IMPORT_USED "$IMPORT_FLOOR"; then
        Say bad "No free port from $IMPORT_FLOOR to 65535."
        exit 1
    fi
    ImportSetEnv "$key" "$FREE_PORT"
    IMPORT_LOG+=("info"$'\t'"$app: port $ctr${proto:+/$proto} → $FREE_PORT${host:+ (was $host)}  \${$key}")
    PORT_KEY="$key"
    PORT_NEW="${ip:+$ip:}\${$key}:$ctr${proto:+/$proto}"
}

# True for host paths that belong to the system, not to the app.
ImportSystemPath() {
    case "$1" in
        /dev|/dev/*|/sys|/sys/*|/proc|/proc/*|/run|/run/*|/var/run|/var/run/*|/etc|/etc/*|/lib|/lib/*|/lib64|/lib64/*|/usr|/usr/*|/boot|/boot/*)
            return 0
            ;;
    esac
    return 1
}

# ImportVolume <app> <base> <spec>: move a bind mount under ${APPS}. Sets
# VOL_NEW to the new spec and VOL_WAS to the old host path, or leaves VOL_NEW
# empty to keep the entry. Named volumes and system paths are kept.
ImportVolume() {
    local app="$1" base="$2" spec="$3" host rest ctr mode="" name dir n=2
    VOL_NEW=""
    VOL_WAS=""
    [[ "$spec" == *:* ]] || return 0
    host="${spec%%:*}"
    rest="${spec#*:}"
    ctr="${rest%%:*}"
    [[ "$rest" == *:* ]] && mode=":${rest#*:}"
    [[ "$host" == *'$'* ]] && return 0
    if [[ "$host" == /etc/localtime && "$ctr" == /etc/localtime ]]; then
        if EnvGet TIME; then
            VOL_NEW='${TIME}'
        fi
        return 0
    fi
    if [[ ( "$host" == /var/run/docker.sock || "$host" == /run/docker.sock ) && "$ctr" == /var/run/docker.sock && "$mode" == ":ro" ]]; then
        if EnvGet DOCKER_SOCK; then
            VOL_NEW='${DOCKER_SOCK}'
        fi
        return 0
    fi
    case "$host" in
        /*|./*|../*|.|'~'|'~/'*) ;;
        *) return 0 ;;
    esac
    ImportSystemPath "$host" && return 0
    name="${ctr%/}"
    name="${name##*/}"
    name="${name//[^A-Za-z0-9._-]/_}"
    [[ -z "$name" || "$name" == "." || "$name" == ".." ]] && name="data"
    dir="$base/$name"
    while [[ -n "${IMPORT_DIRS[$dir]+x}" ]]; do
        dir="$base/$name-$n"
        n=$((n + 1))
    done
    IMPORT_DIRS["$dir"]=1
    VOL_NEW="$dir:$ctr$mode"
    VOL_WAS="$host"
    IMPORT_LOG+=("info"$'\t'"$app: $host → $dir")
}

# Per-app state while rewriting one service block.
ImportResetApp() {
    A_KEY="" A_KEYLINE="" A_CNAME="" A_HOST="" A_PREFIX="" A_BASE=""
    A_LINES=()
    A_PENDING=()
    A_PENDING_KIND=""
    A_PROP_INDENT=-1 A_PROP="" A_IMAGE_IDX=-1 A_HOSTNET=0
    A_HAS_RESTART=0 A_HAS_LOGGING=0 A_HAS_NET=0
    A_HAS_ENV=0 A_ENV_LAST=-1 A_ENV_LEAD="" A_ENV_STYLE="" A_ENV_ITEM_INDENT=-1 A_HAS_TZ=0
    A_HAS_VOL=0 A_VOL_LAST=-1 A_VOL_LEAD="" A_HAS_TIME=0
}

ImportStartApp() {
    local line="$1" key
    ImportResetApp
    key="${line#"${line%%[! ]*}"}"
    key="${key%%:*}"
    key="${key//\"/}"
    key="${key//\'/}"
    A_KEY="$key"
    A_KEYLINE="$line"
    if [[ ${#IMPORT_APPS[@]} -le 1 || "$key" == "$folder" ]]; then
        A_PREFIX="$(ImportEnvName "$folder")"
        A_CNAME="$folder"
        A_HOST="$folder"
        A_BASE="\${APPS}/$folder"
    else
        A_PREFIX="$(ImportEnvName "${folder}_${key}")"
        A_CNAME="${folder}-${key}"
        A_HOST="$key"
        A_BASE="\${APPS}/$folder/$key"
    fi
    [[ -n "${IMPORT_HOSTNET[$key]+x}" ]] && A_HOSTNET=1
    return 0
}

# Short port or volume entry: "- <value>".
ImportShortItem() {
    local kind="$1" line="$2" rest="$3" lead
    lead="${line%%-*}-"
    ImportScalar "$rest"
    if [[ "$kind" == "ports" ]]; then
        if [[ "$A_HOSTNET" -eq 0 ]]; then
            ImportPort "$A_CNAME" "$A_PREFIX" "$SC"
            if [[ -n "$PORT_NEW" ]]; then
                A_LINES+=("$lead \"$PORT_NEW\"$SC_TAIL")
                return 0
            fi
        else
            IMPORT_LOG+=("warn"$'\t'"$A_CNAME: host network, so port $SC was kept as is.")
        fi
        A_LINES+=("$line")
        return 0
    fi
    ImportVolume "$A_CNAME" "$A_BASE" "$SC"
    [[ "$SC" == /etc/localtime:* || "$SC" == *'${TIME}'* ]] && A_HAS_TIME=1
    if [[ -n "$VOL_NEW" ]]; then
        if [[ -n "$VOL_WAS" ]]; then
            A_LINES+=("$lead \"$VOL_NEW\" # was $VOL_WAS")
        else
            A_LINES+=("$lead $VOL_NEW$SC_TAIL")
        fi
    else
        A_LINES+=("$line")
    fi
    A_VOL_LAST=$(( ${#A_LINES[@]} - 1 ))
    A_VOL_LEAD="$lead"
}

# Replace the value of "key:" on a line, keeping its indent and any "- ".
ImportSetLineValue() {
    local line="$1" key="$2" value="$3" prefix
    prefix="${line%%"$key:"*}"
    printf '%s%s: "%s"' "$prefix" "$key" "$value"
}

# Long-syntax port or volume entry, collected in A_PENDING.
ImportFinishPending() {
    [[ ${#A_PENDING[@]} -gt 0 ]] || return 0
    local kind="$A_PENDING_KIND" l t k i target="" pub_i=-1 pub="" proto="" type="" src_i=-1 src="" pad first
    for i in "${!A_PENDING[@]}"; do
        l="${A_PENDING[i]}"
        t="${l#"${l%%[! ]*}"}"
        t="${t#- }"
        [[ "$t" =~ ^([A-Za-z_]+):[[:space:]]*(.*)$ ]] || continue
        k="${BASH_REMATCH[1]}"
        ImportScalar "${BASH_REMATCH[2]}"
        case "$k" in
            target) target="$SC" ;;
            published) pub_i=$i; pub="$SC" ;;
            protocol) proto="$SC" ;;
            type) type="$SC" ;;
            source) src_i=$i; src="$SC" ;;
        esac
    done
    if [[ "$kind" == "ports" && "$A_HOSTNET" -eq 0 && "$target" =~ ^[0-9]+$ && "$pub" != *'$'* ]]; then
        ImportPort "$A_CNAME" "$A_PREFIX" "${target}${proto:+/$proto}"
        if [[ -n "$PORT_KEY" ]]; then
            if (( pub_i >= 0 )); then
                A_PENDING[pub_i]="$(ImportSetLineValue "${A_PENDING[pub_i]}" published "\${$PORT_KEY}")"
            else
                first="${A_PENDING[0]}"
                first="${first%%-*}"
                printf -v pad '%*s' $(( ${#first} + 2 )) ''
                A_PENDING+=("${pad}published: \"\${$PORT_KEY}\"")
            fi
        fi
    fi
    if [[ "$kind" == "volumes" && "$src_i" -ge 0 && ( "$type" == "bind" || -z "$type" ) ]]; then
        ImportVolume "$A_CNAME" "$A_BASE" "$src:$target"
        if [[ -n "$VOL_WAS" ]]; then
            A_PENDING[src_i]="$(ImportSetLineValue "${A_PENDING[src_i]}" source "${VOL_NEW%%:*}") # was $VOL_WAS"
        fi
        [[ "$src" == /etc/localtime ]] && A_HAS_TIME=1
    fi
    A_LINES+=("${A_PENDING[@]}")
    if [[ "$kind" == "volumes" ]]; then
        A_VOL_LAST=$(( ${#A_LINES[@]} - 1 ))
        first="${A_PENDING[0]}"
        A_VOL_LEAD="${first%%-*}-"
    fi
    A_PENDING=()
    A_PENDING_KIND=""
}

# ImportEnvEntry <key> <value>: sets ENV_NEW to the ${KEY} that replaces the
# value (and records the key for the service .env), or empty to keep it.
ImportEnvEntry() {
    local key="$1" val="$2" literal k
    ENV_NEW=""
    case "$key" in
        PUID|PGID|TZ)
            if EnvGet "$key"; then
                ENV_NEW="\${$key}"
                return 0
            fi
            ;;
    esac
    [[ -z "$val" ]] && return 0
    literal="${val//\$\$/}"
    # A value that uses other variables stays in the compose file.
    [[ "$literal" == *'$'* ]] && return 0
    literal="${val//\$\$/\$}"
    if [[ "$literal" == *\'* && "$literal" =~ [\"\\\$] ]]; then
        return 0
    fi
    k="$(ImportEnvName "${A_PREFIX}_${key}")"
    ImportUniqueKey "$k"
    ImportSetEnv "$UKEY" "$literal"
    ENV_NEW="\${$UKEY}"
}

ImportEnvItem() {
    local line="$1" indent="$2" trimmed="$3" lead rest entry k v
    if [[ "$trimmed" == "- "* ]]; then
        lead="${line%%-*}-"
        rest="${trimmed#- }"
        ImportScalar "$rest"
        entry="$SC"
        A_ENV_STYLE="list"
        A_ENV_LEAD="$lead"
        A_ENV_ITEM_INDENT=$indent
        k="${entry%%=*}"
        [[ "$k" == "TZ" ]] && A_HAS_TZ=1
        if [[ "$entry" == *=* ]]; then
            v="${entry#*=}"
            ImportEnvEntry "$k" "$v"
            if [[ -n "$ENV_NEW" ]]; then
                A_LINES+=("$lead $k=$ENV_NEW$SC_TAIL")
                A_ENV_LAST=$(( ${#A_LINES[@]} - 1 ))
                return 0
            fi
        fi
        A_LINES+=("$line")
        A_ENV_LAST=$(( ${#A_LINES[@]} - 1 ))
        return 0
    fi
    if (( A_ENV_ITEM_INDENT < 0 || indent == A_ENV_ITEM_INDENT )) && [[ "$trimmed" =~ ^([A-Za-z_][A-Za-z0-9_.-]*)[[:space:]]*:(.*)$ ]]; then
        k="${BASH_REMATCH[1]}"
        rest="${BASH_REMATCH[2]}"
        A_ENV_STYLE="map"
        A_ENV_ITEM_INDENT=$indent
        A_ENV_LEAD="${line%%[! ]*}"
        [[ "$k" == "TZ" ]] && A_HAS_TZ=1
        ImportScalar "$rest"
        if [[ "$SC" != "|"* && "$SC" != ">"* ]]; then
            ImportEnvEntry "$k" "$SC"
            if [[ -n "$ENV_NEW" ]]; then
                A_LINES+=("$A_ENV_LEAD$k: \"$ENV_NEW\"$SC_TAIL")
                A_ENV_LAST=$(( ${#A_LINES[@]} - 1 ))
                return 0
            fi
        fi
        A_LINES+=("$line")
        A_ENV_LAST=$(( ${#A_LINES[@]} - 1 ))
        return 0
    fi
    A_LINES+=("$line")
    (( A_ENV_LAST >= 0 )) && A_ENV_LAST=$(( ${#A_LINES[@]} - 1 ))
    return 0
}

# A line inside the current app block.
ImportAppLine() {
    local line="$1" indent="$2" trimmed="$3" key rest
    (( A_PROP_INDENT < 0 )) && A_PROP_INDENT=$indent
    if (( indent <= A_PROP_INDENT )); then
        ImportFinishPending
        key="${trimmed%%:*}"
        rest="${trimmed#*:}"
        rest="${rest#"${rest%%[![:space:]]*}"}"
        A_PROP="$key"
        case "$key" in
            container_name|hostname)
                A_PROP="dropped"
                return 0
                ;;
            restart) A_HAS_RESTART=1 ;;
            logging) A_HAS_LOGGING=1 ;;
            network_mode|networks) A_HAS_NET=1 ;;
            image) A_IMAGE_IDX=${#A_LINES[@]} ;;
            ports|volumes|environment)
                [[ "$key" == "environment" ]] && A_HAS_ENV=1
                [[ "$key" == "volumes" ]] && A_HAS_VOL=1
                if [[ -n "$rest" && "$rest" != \#* ]]; then
                    IMPORT_LOG+=("warn"$'\t'"$A_KEY: $key written on one line was kept as is.")
                    A_PROP="flow"
                fi
                ;;
        esac
        A_LINES+=("$line")
        return 0
    fi
    case "$A_PROP" in
        dropped)
            return 0
            ;;
        ports|volumes)
            if [[ "$trimmed" == "- "* || "$trimmed" == "-" ]]; then
                ImportFinishPending
                rest="${trimmed#-}"
                rest="${rest#"${rest%%[![:space:]]*}"}"
                if [[ -z "$rest" || "$rest" =~ ^[A-Za-z_]+:([[:space:]]|$) ]]; then
                    A_PENDING=("$line")
                    A_PENDING_KIND="$A_PROP"
                    return 0
                fi
                ImportShortItem "$A_PROP" "$line" "$rest"
                return 0
            fi
            if [[ ${#A_PENDING[@]} -gt 0 ]]; then
                A_PENDING+=("$line")
                return 0
            fi
            ;;
        environment)
            ImportEnvItem "$line" "$indent" "$trimmed"
            return 0
            ;;
    esac
    A_LINES+=("$line")
}

# Write the current app to IMPORT_OUT with the house lines added.
ImportFlushApp() {
    [[ -n "${A_KEY:-}" ]] || return 0
    ImportFinishPending
    local pad i n need_tz=0 need_time=0 added=0
    local -a tail=()
    local pi="$A_PROP_INDENT"
    (( pi < 0 )) && pi=4
    printf -v pad '%*s' "$pi" ''
    if EnvGet TZ && [[ "$A_HAS_TZ" -eq 0 && ( "$A_HAS_ENV" -eq 0 || "$A_ENV_LAST" -ge 0 ) ]]; then
        need_tz=1
    fi
    if EnvGet TIME && [[ "$A_HAS_TIME" -eq 0 && ( "$A_HAS_VOL" -eq 0 || "$A_VOL_LAST" -ge 0 ) ]]; then
        need_time=1
    fi
    # Keep trailing blank lines after the lines added below.
    n=${#A_LINES[@]}
    while (( n > 0 )) && [[ -z "${A_LINES[n-1]//[[:space:]]/}" ]]; do
        tail=("" "${tail[@]}")
        n=$((n - 1))
    done
    IMPORT_OUT+=("$A_KEYLINE")
    IMPORT_OUT+=("${pad}container_name: \"$A_CNAME\"")
    [[ "$A_HOSTNET" -eq 1 ]] || IMPORT_OUT+=("${pad}hostname: \"$A_HOST\"")
    for ((i = 0; i < n; i++)); do
        IMPORT_OUT+=("${A_LINES[i]}")
        if (( i == A_IMAGE_IDX )); then
            ImportAddRunLines "$pad"
            added=1
        fi
        if (( i == A_ENV_LAST && need_tz == 1 )); then
            if [[ "$A_ENV_STYLE" == "map" ]]; then
                IMPORT_OUT+=("${A_ENV_LEAD}TZ: \"\${TZ}\"")
            else
                IMPORT_OUT+=("$A_ENV_LEAD TZ=\${TZ}")
            fi
        fi
        if (( i == A_VOL_LAST && need_time == 1 )); then
            IMPORT_OUT+=("$A_VOL_LEAD \${TIME}")
        fi
    done
    [[ "$added" -eq 1 ]] || ImportAddRunLines "$pad"
    if [[ "$need_time" -eq 1 && "$A_HAS_VOL" -eq 0 ]]; then
        IMPORT_OUT+=("${pad}volumes:" "${pad}  - \${TIME}")
    fi
    if [[ "$need_tz" -eq 1 && "$A_HAS_ENV" -eq 0 ]]; then
        IMPORT_OUT+=("${pad}environment:" "${pad}  - TZ=\${TZ}")
    fi
    if [[ "$A_HAS_LOGGING" -eq 0 ]] && EnvGet DOCKERLOGGING_MAXFILE && EnvGet DOCKERLOGGING_MAXSIZE; then
        IMPORT_OUT+=(
            "${pad}logging:"
            "${pad}  driver: json-file"
            "${pad}  options:"
            "${pad}    max-file: \${DOCKERLOGGING_MAXFILE}"
            "${pad}    max-size: \${DOCKERLOGGING_MAXSIZE}"
        )
    fi
    [[ ${#tail[@]} -gt 0 ]] && IMPORT_OUT+=("${tail[@]}")
    ImportResetApp
}

# restart and network_mode go right after image, like the stub.
ImportAddRunLines() {
    local pad="$1"
    [[ "$A_HAS_RESTART" -eq 1 ]] || IMPORT_OUT+=("${pad}restart: unless-stopped")
    if [[ "$A_HAS_NET" -eq 0 && ${#IMPORT_APPS[@]} -le 1 ]]; then
        IMPORT_OUT+=("${pad}network_mode: bridge #comment out if using multiple networks or containers")
    fi
}

# Prints "app<TAB>key" for each service key and "host<TAB>key" for each one
# with network_mode: host. No YAML parser: reads the services block by indent.
ImportScanApps() {
    awk '
        { sub(/\r$/, "") }
        /^services[ \t]*:/ { s = 1; next }
        /^[^ \t#]/ { s = 0; next }
        !s || /^[ \t]*(#.*)?$/ { next }
        {
            match($0, /^ */)
            if (!i) i = RLENGTH
            if (RLENGTH == i) {
                k = substr($0, i + 1)
                sub(/[ \t]*:.*$/, "", k)
                gsub(/["\047]/, "", k)
                app = k
                print "app\t" k
                next
            }
            if ($0 ~ /^[ \t]+network_mode:[ \t]*["\047]?host["\047]?[ \t]*(#.*)?$/) print "host\t" app
        }
    ' <<<"$1"
}

# Compose text → IMPORT_OUT in the house layout.
ImportRewrite() {
    local text="$1" line trimmed indent key in_svc=0 svc_indent=-1 kind name
    IMPORT_OUT=("name: \"$folder\"")
    IMPORT_APPS=()
    IMPORT_HOSTNET=()
    while IFS=$'\t' read -r kind name; do
        case "$kind" in
            app) IMPORT_APPS+=("$name") ;;
            host) IMPORT_HOSTNET["$name"]=1 ;;
        esac
    done < <(ImportScanApps "$text")
    ImportResetApp
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" == $'\t'* ]]; then
            Say bad "The paste is indented with tabs. Compose files need spaces."
            exit 1
        fi
        trimmed="${line#"${line%%[! ]*}"}"
        indent=$(( ${#line} - ${#trimmed} ))
        if [[ -z "${trimmed//[[:space:]]/}" || "$trimmed" == \#* ]]; then
            if [[ -n "$A_KEY" ]]; then
                # A blank line or comment closes a long-syntax entry first.
                ImportFinishPending
                A_LINES+=("$line")
            else
                IMPORT_OUT+=("$line")
            fi
            continue
        fi
        [[ "$trimmed" == "---" || "$trimmed" == "..." ]] && continue
        if (( indent == 0 )); then
            ImportFlushApp
            in_svc=0
            key="${trimmed%%:*}"
            case "$key" in
                version|name) continue ;;
                services)
                    in_svc=1
                    svc_indent=-1
                    IMPORT_OUT+=("services:")
                    continue
                    ;;
            esac
            IMPORT_OUT+=("$line")
            continue
        fi
        if (( in_svc == 0 )); then
            IMPORT_OUT+=("$line")
            continue
        fi
        (( svc_indent < 0 )) && svc_indent=$indent
        if (( indent <= svc_indent )); then
            ImportFlushApp
            ImportStartApp "$line"
            continue
        fi
        ImportAppLine "$line" "$indent" "$trimmed"
    done <<<"$text"
    ImportFlushApp
    # Drop blank lines at the end.
    while [[ ${#IMPORT_OUT[@]} -gt 0 && -z "${IMPORT_OUT[-1]//[[:space:]]/}" ]]; do
        unset 'IMPORT_OUT[-1]'
    done
}

# How a value is written to the service .env: bare when safe, else quoted.
ImportEnvFileValue() {
    local v="$1"
    if [[ "$v" =~ ^[A-Za-z0-9_./:@,+=%-]*$ ]]; then
        printf '%s' "$v"
    elif [[ "$v" != *\'* ]]; then
        printf "'%s'" "$v"
    else
        printf '"%s"' "$v"
    fi
}

ImportCheckName() {
    if ! ValidServiceName "$1"; then
        Say bad "Invalid service name: $1"
        Say info "Use letters, numbers, dot, dash, or underscore."
        return 1
    fi
    if [[ -e "$APPS/$1" || -e "$(ArchiveDir)/$1" ]]; then
        Say bad "Service already exists: $1"
        return 1
    fi
    return 0
}

# A folder name suggestion: --name, else the image name; for compose, the
# only app's key, else the file's name: line.
ImportDefaultName() {
    local kind="$1" v=""
    if [[ "$kind" == "run" ]]; then
        v="$RUN_NAME"
        if [[ -z "$v" ]]; then
            v="${RUN_IMAGE%%@*}"
            v="${v##*/}"
            v="${v%%:*}"
        fi
    elif [[ ${#IMPORT_APPS[@]} -eq 1 ]]; then
        v="${IMPORT_APPS[0]}"
    else
        v="$(sed -nE 's/^name:[[:space:]]*["'\'']?([^"'\''[:space:]#]+).*/\1/p' <<<"$IMPORT_TEXT" | head -n 1)"
    fi
    v="${v,,}"
    v="${v//[^a-z0-9._-]/-}"
    printf '%s' "$v"
}

ImportLoadKnownKeys() {
    local f line
    IMPORT_KNOWN=()
    while IFS= read -r f; do
        [[ -f "$f" ]] || continue
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]] && IMPORT_KNOWN["${BASH_REMATCH[2]}"]=1
        done <"$f"
    done < <(AllEnvFiles)
}

# Each ${VAR} or $VAR in compose text on stdin, as name<TAB>mode<TAB>message.
# mode is "default" (${VAR:-x}, ${VAR-x}, ${VAR:+x}), "required" (${VAR:?msg},
# message is msg), or "plain". Skips $$ and full-line # comments.
ImportVarRefs() {
    awk '
        /^[[:space:]]*#/ { next }
        {
            s = $0
            gsub(/[$][$]/, "", s)
            while (match(s, /[$][{]?[A-Za-z_][A-Za-z0-9_]*/)) {
                n = substr(s, RSTART, RLENGTH)
                rest = substr(s, RSTART + RLENGTH)
                brace = (substr(n, 2, 1) == "{")
                sub(/^[$][{]?/, "", n)
                mode = "plain"; msg = ""
                if (brace && rest ~ /^:?[-+]/) {
                    mode = "default"
                } else if (brace && rest ~ /^:?[?]/) {
                    mode = "required"
                    msg = rest
                    sub(/^:?[?]/, "", msg)
                    e = index(msg, "}")
                    if (e) msg = substr(msg, 1, e - 1)
                }
                print n "\t" mode "\t" msg
                s = rest
            }
        }
    '
}

# True for a name that holds a secret this host can make up itself. API and
# access keys usually come from another service, so they are left to the user.
ImportSecretName() {
    local n="${1^^}"
    [[ "$n" == *API_KEY* || "$n" == *ACCESS_KEY* ]] && return 1
    [[ "_${n}_" =~ _(PASSWORD|PASSWD|PASS|PASSPHRASE|SECRET|SECRETS|TOKEN|KEY|SALT|PEPPER)_ ]] && return 0
    [[ "$n" == *PASSWORD* || "$n" == *SECRET* ]]
}

# ImportRandom <length>: letters and digits only, so the value is safe in a
# .env, YAML, and a database URL.
ImportRandom() {
    local want="$1" s=""
    while (( ${#s} < want )); do
        if [[ -r /dev/urandom ]]; then
            s+="$(LC_ALL=C tr -dc 'A-Za-z0-9' < <(head -c 512 /dev/urandom))"
        elif command -v openssl >/dev/null 2>&1; then
            s+="$(openssl rand -hex 32)"
        else
            return 1
        fi
    done
    printf '%s' "${s:0:want}"
}

ImportB64Url() {
    openssl base64 -A | tr '+/' '-_' | tr -d '='
}

# ImportJwt <role> <secret>: an HS256 token for that role, good for five
# years, like the ANON_KEY and SERVICE_ROLE_KEY a Supabase stack signs with
# its JWT_SECRET.
ImportJwt() {
    local role="$1" secret="$2" now exp head body sig
    now="$(date +%s)"
    exp=$((now + 5 * 365 * 24 * 3600))
    head="$(printf '%s' '{"alg":"HS256","typ":"JWT"}' | ImportB64Url)" || return 1
    body="$(printf '{"role":"%s","iss":"supabase","iat":%s,"exp":%s}' "$role" "$now" "$exp" | ImportB64Url)" || return 1
    sig="$(printf '%s.%s' "$head" "$body" | openssl dgst -sha256 -hmac "$secret" -binary | ImportB64Url)" || return 1
    [[ -n "$sig" ]] || return 1
    printf '%s.%s.%s' "$head" "$body" "$sig"
}

# Vars the pasted compose uses with no default and no value in the project
# .env, this import's keys, or the shell. Offers random secrets and next free
# ports for them, lets the user type the rest, and adds them all to the
# service .env (empty when skipped) so docker compose has a value for each.
ImportFillUnset() {
    local line name mode m answer kind value jwt_secret="" generated=0 typed=0 empty=0
    local port_re='^[[:space:]]*-[[:space:]]*["'\'']?([0-9.]+:|\$\{[A-Za-z0-9_]+\}:)?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?:[0-9]'
    local pub_re='^[[:space:]]*published:[[:space:]]*["'\'']?\$\{?([A-Za-z_][A-Za-z0-9_]*)'
    local -a order=() missing=() auto=() other=()
    local -A seen=() need=() hint=() known=() kinds=() portvar=()

    if [[ -n "${envFile:-}" && -f "$envFile" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]] && known["${BASH_REMATCH[2]}"]=1
        done <"$envFile"
    fi
    for name in "${IMPORT_ENV_ORDER[@]}"; do known["$name"]=1; done
    for name in "${!SHELL_ENV[@]}"; do known["$name"]=1; done

    while IFS=$'\t' read -r name mode m; do
        [[ -n "$name" ]] || continue
        if [[ -z "${seen[$name]+x}" ]]; then
            seen["$name"]=1
            order+=("$name")
        fi
        [[ "$mode" != "default" ]] && need["$name"]=1
        [[ -n "$m" && -z "${hint[$name]:-}" ]] && hint["$name"]="$m"
    done < <(printf '%s\n' "${IMPORT_OUT[@]}" | ImportVarRefs)

    for line in "${IMPORT_OUT[@]}"; do
        if [[ "$line" =~ $port_re ]]; then
            portvar["${BASH_REMATCH[2]}"]=1
        elif [[ "$line" =~ $pub_re ]]; then
            portvar["${BASH_REMATCH[1]}"]=1
        fi
    done

    for name in "${order[@]}"; do
        [[ -n "${need[$name]+x}" && -z "${known[$name]+x}" ]] && missing+=("$name")
    done
    [[ ${#missing[@]} -gt 0 ]] || return 0

    # JWT_SECRET first, so a token signed with it can follow.
    for name in "${missing[@]}"; do
        if [[ -n "${portvar[$name]+x}" ]]; then
            kinds["$name"]="port"
        elif [[ "$name" == "ANON_KEY" || "$name" == "SERVICE_ROLE_KEY" ]] && [[ " ${missing[*]} " == *" JWT_SECRET "* ]] && command -v openssl >/dev/null 2>&1; then
            kinds["$name"]="token"
        elif ImportSecretName "$name"; then
            kinds["$name"]="secret"
        else
            kinds["$name"]="other"
        fi
    done
    for name in "${missing[@]}"; do
        [[ "${kinds[$name]}" == "other" ]] && other+=("$name") || auto+=("$name")
    done

    Say warn "${#missing[@]} var(s) in the compose file have no value:"
    for name in "${missing[@]}"; do
        case "${kinds[$name]}" in
            port) kind="next free port" ;;
            secret) kind="random secret" ;;
            token) kind="token signed with JWT_SECRET" ;;
            *) kind="${hint[$name]:-}" ;;
        esac
        printf '    %b%s%b  %b%s%b\n' "$c_teal" "$name" "$c_reset" "$c_dim" "$kind" "$c_reset"
    done
    printf '\n'

    if [[ ${#auto[@]} -gt 0 ]]; then
        answer="$(Ask "Make the ${#auto[@]} secret(s) and port(s) now? [Y/n]")"
        if [[ -z "$answer" || "$answer" == [yY] ]]; then
            for name in "${missing[@]}"; do
                [[ "${kinds[$name]}" == "secret" ]] || continue
                if [[ "${name^^}" == *KEY_BASE* ]]; then
                    value="$(ImportRandom 64)"
                else
                    value="$(ImportRandom 32)"
                fi
                kinds["$name"]="done"
                IMPORT_ENV_VAL["$name"]="$value"
                [[ "$name" == "JWT_SECRET" ]] && jwt_secret="$value"
                generated=$((generated + 1))
            done
            for name in "${missing[@]}"; do
                case "${kinds[$name]}" in
                    port)
                        if ! TakeFreePort IMPORT_USED "$IMPORT_FLOOR"; then
                            Say bad "No free port from $IMPORT_FLOOR to 65535."
                            exit 1
                        fi
                        IMPORT_ENV_VAL["$name"]="$FREE_PORT"
                        ;;
                    token)
                        [[ -n "$jwt_secret" ]] || continue
                        if [[ "$name" == "ANON_KEY" ]]; then
                            value="$(ImportJwt anon "$jwt_secret")" || value=""
                        else
                            value="$(ImportJwt service_role "$jwt_secret")" || value=""
                        fi
                        [[ -n "$value" ]] || continue
                        IMPORT_ENV_VAL["$name"]="$value"
                        ;;
                    *) continue ;;
                esac
                kinds["$name"]="done"
                generated=$((generated + 1))
            done
        fi
    fi

    if [[ ${#other[@]} -gt 0 ]]; then
        answer="$(Ask "Type values for the other ${#other[@]} now? Enter skips one. [y/N]")"
        if [[ "$answer" == [yY] ]]; then
            for name in "${other[@]}"; do
                value="$(Ask "$name${hint[$name]:+ (${hint[$name]})}:")"
                [[ -n "$value" ]] || continue
                IMPORT_ENV_VAL["$name"]="$value"
                kinds["$name"]="done"
                typed=$((typed + 1))
            done
        fi
    fi

    for name in "${missing[@]}"; do
        IMPORT_ENV_ORDER+=("$name")
        IMPORT_TAKEN["$name"]=1
        if [[ "${kinds[$name]}" != "done" ]]; then
            IMPORT_ENV_VAL["$name"]=""
            empty=$((empty + 1))
        fi
    done
    [[ "$generated" -gt 0 ]] && IMPORT_LOG+=("ok"$'\t'"Made $generated secret(s) and port(s) for $folder/.env")
    [[ "$typed" -gt 0 ]] && IMPORT_LOG+=("ok"$'\t'"Set $typed value(s) you typed")
    [[ "$empty" -gt 0 ]] && IMPORT_LOG+=("warn"$'\t'"$empty key(s) left empty in $folder/.env; fill them in before dc up (dc env $folder)")
    return 0
}

# docker compose config -q on the result. Return 1 when it fails, 0 when it
# passes or docker is not available here.
ImportValidate() {
    local dir="$IMPORT_TMP/check" err key line
    mkdir -p "$dir" || return 0
    printf '%s\n' "${IMPORT_OUT[@]}" >"$dir/$COMPOSE_FILE"
    : >"$dir/import.env"
    for key in "${IMPORT_ENV_ORDER[@]}"; do
        printf '%s=%s\n' "$key" "$(ImportEnvFileValue "${IMPORT_ENV_VAL[$key]}")" >>"$dir/import.env"
    done
    if ! ( CheckDockerCompose ) >/dev/null 2>&1; then
        Say info "Docker Compose not found here; skipped the compose check."
        return 0
    fi
    CheckDockerCompose
    if err="$("${DockerCmd[@]}" --file "$dir/$COMPOSE_FILE" --env-file "$envFile" --env-file "$dir/import.env" config -q 2>&1 </dev/null)"; then
        Say ok "docker compose config: valid"
        return 0
    fi
    # An env_file the paste names is not in the new folder yet; that is for
    # the user to copy in, not a problem with the file.
    if [[ "$err" == *"env file"*"not found"* ]]; then
        Say warn "An env_file it lists is not in $folder yet. Copy it in before dc up."
        return 0
    fi
    Say bad "docker compose config found a problem:"
    while IFS= read -r line; do
        printf '     %s\n' "$line"
    done <<<"$err"
    return 1
}

Import() {
    local kind first compose name default answer target svc_env key line level msg valid=1
    Banner "import"
    if [[ -n "${folder:-}" && "$folder" != "all" ]]; then
        ImportCheckName "$folder" || exit 1
    else
        folder=""
    fi
    IMPORT_TMP="$(mktemp -d)" || exit 1
    trap 'rm -rf "$IMPORT_TMP"' EXIT
    IMPORT_LOG=()
    IMPORT_ENV_ORDER=()
    IMPORT_ENV_VAL=()
    IMPORT_TAKEN=()
    IMPORT_DIRS=()
    IMPORT_USED=()

    ImportRead
    if [[ -z "${IMPORT_TEXT//[[:space:]]/}" ]]; then
        Say bad "Nothing was pasted."
        Say info "dc import myapp, then paste; or dc import myapp < file"
        exit 1
    fi
    first="$(ImportFirstLine "$IMPORT_TEXT")"
    if ImportIsRun "$first"; then
        kind="run"
        if ! ImportTokenize "$IMPORT_TEXT"; then
            Say bad "A quote in the docker run command is not closed."
            exit 1
        fi
        ImportParseRun || exit 1
        ImportRunCompose >"$IMPORT_TMP/run.yml" || exit 1
        compose="$(<"$IMPORT_TMP/run.yml")"
        Say ok "Read a docker run command for $RUN_IMAGE."
        [[ -n "$IMPORT_TRAILING" ]] && Say warn "Ignored after the command: ${IMPORT_TRAILING:0:60}"
    elif grep -qE '^services[[:space:]]*:' <<<"$IMPORT_TEXT"; then
        kind="compose"
        compose="$IMPORT_TEXT"
        Say ok "Read a compose file."
    else
        Say bad "That is not a docker run command or a compose file with services:."
        exit 1
    fi

    if [[ -z "$folder" ]]; then
        IMPORT_APPS=()
        while IFS=$'\t' read -r line name; do
            [[ "$line" == "app" ]] && IMPORT_APPS+=("$name")
        done < <(ImportScanApps "$compose")
        default="$(ImportDefaultName "$kind")"
        name="$(Ask "Service name${default:+ [$default]}:")"
        name="${name:-$default}"
        folder="${name,,}"
        ImportCheckName "$folder" || exit 1
    fi

    IMPORT_FLOOR="$(EnvStartingPort)"
    LoadEnvPorts IMPORT_USED
    LoadListeningPorts IMPORT_USED
    ImportLoadKnownKeys
    ImportRewrite "$compose"
    if [[ ${#IMPORT_APPS[@]} -eq 0 ]]; then
        Say bad "No services found in the paste."
        exit 1
    fi

    target="$APPS/$folder/$COMPOSE_FILE_DISABLED"
    svc_env="$APPS/$folder/.env"
    printf '\n'
    Say info "$folder/$COMPOSE_FILE_DISABLED"
    for line in "${IMPORT_OUT[@]}"; do
        printf '    %b%s%b\n' "$c_dim" "$line" "$c_reset"
    done
    printf '\n'
    ImportFillUnset
    if [[ ${#IMPORT_ENV_ORDER[@]} -gt 0 ]]; then
        Say info "$folder/.env"
        for key in "${IMPORT_ENV_ORDER[@]}"; do
            printf '    %b%s%b=%s\n' "$c_teal" "$key" "$c_reset" "$(ImportEnvFileValue "${IMPORT_ENV_VAL[$key]}")"
        done
        printf '\n'
    fi
    for line in "${IMPORT_LOG[@]}"; do
        level="${line%%$'\t'*}"
        msg="${line#*$'\t'}"
        Say "$level" "$msg"
    done
    ImportValidate || valid=0

    if [[ "$valid" -eq 1 ]]; then
        answer="$(Ask "Write $folder (disabled) with ${#IMPORT_ENV_ORDER[@]} key(s) in $folder/.env? [y/N]")"
    else
        answer="$(Ask "Write it anyway (disabled) so you can fix it with dc edit? [y/N]")"
    fi
    if [[ "$answer" != [yY] ]]; then
        Say info "Nothing written."
        return 0
    fi

    if ! mkdir -p "$APPS/$folder" || ! printf '%s\n' "${IMPORT_OUT[@]}" >"$target"; then
        Say bad "Could not write $target."
        exit 1
    fi
    Say ok "Wrote $target"
    if [[ ${#IMPORT_ENV_ORDER[@]} -gt 0 ]]; then
        # The folder is new, so its .env is too; dc loads it after the
        # project .env for this service only.
        {
            printf '# %s service env\n' "$folder"
            for key in "${IMPORT_ENV_ORDER[@]}"; do
                printf '%s=%s\n' "$key" "$(ImportEnvFileValue "${IMPORT_ENV_VAL[$key]}")"
            done
        } >"$svc_env" || {
            Say bad "Could not write $svc_env."
            exit 1
        }
        Say ok "Wrote ${#IMPORT_ENV_ORDER[@]} key(s) to $svc_env"
    fi
    Say warn "Disabled until you check it."
    Say next "dc edit $folder"
    Say next "dc up $folder"
}

TidyFixedHeader() {
    case "$1" in
        "Script Settings"|"Universal Settings"|"User Specific Settings"|"Ports"|"Other") return 0 ;;
        *) return 1 ;;
    esac
}

TidyEnvWriteSection() {
    local out="$1" title="$2"
    shift 2
    local key wrote=0
    for key in "$@"; do
        [[ -n "${ENV_TIDY_VAL[$key]+x}" ]] || continue
        if [[ "$wrote" -eq 0 ]]; then
            printf '# %s\n' "$title" >>"$out"
            wrote=1
        fi
        printf '%s=%s\n' "$key" "${ENV_TIDY_VAL[$key]}" >>"$out"
        unset "ENV_TIDY_VAL[$key]"
        unset "ENV_TIDY_CAT[$key]"
    done
    [[ "$wrote" -eq 1 ]] && printf '\n' >>"$out"
}

TidyEnv() {
    local line key val sort_key out answer title current="" i j wrote
    local top=0 ports=0 cats=0 other=0 dups=0
    local -a port_rows=() other_keys=() cat_order=() order_cat=() order_key=()
    local -A ENV_TIDY_VAL=()
    local -A ENV_TIDY_CAT=()
    local -A seen=()
    local -A cat_seen=()

    if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
        if [[ ${#EXTRA_ARGS[@]} -eq 1 && "${EXTRA_ARGS[0]}" == "--undo" ]]; then
            RestoreEnv
            return
        fi
        Say bad "Tidy takes an optional --undo."
        Say next "dc tidy"
        Say next "dc tidy --undo"
        exit 1
    fi
    Banner "tidy"
    if [[ ! -f "$envFile" ]]; then
        Say bad "Env file does not exist: $envFile"
        exit 1
    fi
    if [[ ! -w "$envFile" ]]; then
        Say bad "Cannot write $envFile."
        exit 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        if [[ -z "$line" ]]; then
            continue
        fi
        if [[ "$line" == \#* ]]; then
            title="${line#\#}"
            title="${title#"${title%%[![:space:]]*}"}"
            title="${title%"${title##*[![:space:]]}"}"
            if [[ -z "$title" ]] || TidyFixedHeader "$title"; then
                current=""
            else
                current="$title"
                if [[ -z "${cat_seen[$current]+x}" ]]; then
                    cat_seen["$current"]=1
                    cat_order+=("$current")
                fi
            fi
            continue
        fi
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"
        if [[ -n "${seen[$key]+x}" ]]; then
            dups=$((dups + 1))
        fi
        seen["$key"]=1
        ENV_TIDY_VAL["$key"]="$val"
        ENV_TIDY_CAT["$key"]="$current"
        order_cat+=("$current")
        order_key+=("$key")
    done < "$envFile"
    if [[ ${#ENV_TIDY_VAL[@]} -eq 0 ]]; then
        Say info "Env file has no variables."
        return 0
    fi

    out="$(mktemp)" || exit 1
    TidyEnvWriteSection "$out" "Script Settings" \
        APPS ARCHIVE COMPOSE_FILE COMPOSE_FILE_DISABLED STUB_FILE STARTING_PORT
    TidyEnvWriteSection "$out" "Universal Settings" \
        COMPOSE_VERSION COMPOSE_HTTP_TIMEOUT DOCKER_CLIENT_TIMEOUT \
        DOCKERLOGGING_MAXFILE DOCKERLOGGING_MAXSIZE TIME DOCKER_SOCK
    TidyEnvWriteSection "$out" "User Specific Settings" \
        PUID PGID TZ
    top=$(( ${#seen[@]} - ${#ENV_TIDY_VAL[@]} ))

    for key in "${!ENV_TIDY_VAL[@]}"; do
        if [[ "$key" == *_PORT_* ]]; then
            val="${ENV_TIDY_VAL[$key]}"
            sort_key="${val%%[!0-9]*}"
            [[ "$sort_key" =~ ^[0-9]+$ ]] || sort_key=999999
            port_rows+=("$(printf '%06d\t%s' "$sort_key" "$key")")
            unset "ENV_TIDY_CAT[$key]"
        fi
    done

    if [[ ${#port_rows[@]} -gt 0 ]]; then
        printf '# Ports\n' >>"$out"
        while IFS=$'\t' read -r sort_key key; do
            [[ -n "$key" ]] || continue
            printf '%s=%s\n' "$key" "${ENV_TIDY_VAL[$key]}" >>"$out"
            unset "ENV_TIDY_VAL[$key]"
            ports=$((ports + 1))
        done < <(printf '%s\n' "${port_rows[@]}" | LC_ALL=C sort)
        printf '\n' >>"$out"
    fi

    for title in "${cat_order[@]}"; do
        wrote=0
        for i in "${!order_key[@]}"; do
            key="${order_key[$i]}"
            [[ "${ENV_TIDY_CAT[$key]:-}" == "$title" ]] || continue
            [[ -n "${ENV_TIDY_VAL[$key]+x}" ]] || continue
            for ((j=i+1; j<${#order_key[@]}; j++)); do
                if [[ "${order_key[$j]}" == "$key" ]]; then
                    continue 2
                fi
            done
            if [[ "$wrote" -eq 0 ]]; then
                printf '# %s\n' "$title" >>"$out"
                wrote=1
            fi
            printf '%s=%s\n' "$key" "${ENV_TIDY_VAL[$key]}" >>"$out"
            unset "ENV_TIDY_VAL[$key]"
            unset "ENV_TIDY_CAT[$key]"
        done
        if [[ "$wrote" -eq 1 ]]; then
            printf '\n' >>"$out"
            cats=$((cats + 1))
        fi
    done

    for key in "${!ENV_TIDY_VAL[@]}"; do
        other_keys+=("$key")
    done
    if [[ ${#other_keys[@]} -gt 0 ]]; then
        printf '# Other\n' >>"$out"
        while IFS= read -r key; do
            [[ -n "$key" ]] || continue
            printf '%s=%s\n' "$key" "${ENV_TIDY_VAL[$key]}" >>"$out"
            other=$((other + 1))
        done < <(printf '%s\n' "${other_keys[@]}" | LC_ALL=C sort)
        printf '\n' >>"$out"
    fi

    Say info "Top settings: $top"
    Say info "Ports: $ports"
    Say info "Categories: $cats"
    Say info "Other: $other"
    if [[ "$dups" -gt 0 ]]; then
        Say warn "Duplicate keys kept the last value: $dups"
    fi
    answer="$(Ask "Rewrite $envFile? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        rm -f "$out"
        Say info "Left $envFile unchanged."
        return 0
    fi
    local bak
    bak="$(BackupPathFor "$envFile")" || {
        rm -f "$out"
        Say bad "Could not create backup folder."
        exit 1
    }
    cp "$envFile" "$bak" || {
        rm -f "$out"
        Say bad "Could not write $bak."
        exit 1
    }
    if ! mv "$out" "$envFile"; then
        rm -f "$out"
        Say bad "Could not rewrite $envFile."
        exit 1
    fi
    Say ok "Organized $envFile."
    Say info "Previous file saved as $bak."
}

RestoreEnv() {
    local bak answer

    Banner "tidy undo"
    bak="$(ResolveBackupPath "$envFile" || true)"
    if [[ ! -f "$bak" ]]; then
        Say bad "No tidy backup found."
        Say info "Expected $(BackupDirFor "$envFile")/$(basename "$envFile").bak"
        Say info "dc tidy creates that file before it rewrites .env."
        exit 1
    fi
    if [[ ! -r "$bak" ]]; then
        Say bad "Cannot read $bak."
        exit 1
    fi
    Say info "Backup: $bak"
    if [[ -f "$envFile" ]]; then
        Say warn "This replaces $envFile."
    fi
    answer="$(Ask "Restore .env from the tidy backup? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left $envFile unchanged."
        return 0
    fi
    if [[ -e "$envFile" && ! -w "$envFile" ]]; then
        Say bad "Cannot write $envFile."
        exit 1
    fi
    if [[ -e "$(dirname "$envFile")" && ! -w "$(dirname "$envFile")" ]]; then
        Say bad "Cannot write in $(dirname "$envFile")."
        exit 1
    fi
    cp "$bak" "$envFile" || {
        Say bad "Could not restore $envFile."
        exit 1
    }
    Say ok "Restored $envFile from $bak."
}

MarkUsedPort() {
    local -n _ports=$1
    local raw="$2" port
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    [[ "$raw" =~ ^([0-9]+) ]] || return 1
    port="${BASH_REMATCH[1]}"
    [[ "$port" -ge 1 && "$port" -le 65535 ]] || return 1
    _ports["$port"]=1
}

LoadEnvPortsFromFile() {
    local name=$1
    local file=$2
    local key value
    [[ -f "$file" ]] || return 0
    while IFS='=' read -r key value || [[ -n "$key" ]]; do
        key="${key%"${key##*[![:space:]]}"}"
        key="${key//$'\r'/}"
        [[ "$key" == "STARTING_PORT" ]] && continue
        [[ "$key" == *_PORT_* && "$key" != \#* ]] || continue
        MarkUsedPort "$name" "$value"
    done < "$file"
}

LoadEnvPorts() {
    local name=$1
    local file
    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        LoadEnvPortsFromFile "$name" "$file"
    done < <(AllEnvFiles)
}

EnvStartingPort() {
    local raw="${STARTING_PORT:-5000}"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    if [[ "$raw" =~ ^[0-9]+$ && "$raw" -ge 1 && "$raw" -le 65535 ]]; then
        printf '%s\n' "$raw"
        return 0
    fi
    printf '5000\n'
}

LoadListeningPorts() {
    local name=$1
    local line
    if command -v ss >/dev/null 2>&1; then
        while IFS= read -r line; do
            [[ "$line" =~ :([0-9]+)([[:space:]]|$) ]] || continue
            MarkUsedPort "$name" "${BASH_REMATCH[1]}"
        done < <(ss -H -lnt 2>/dev/null || true)
        return 0
    fi
    if command -v netstat >/dev/null 2>&1; then
        while IFS= read -r line; do
            [[ "$line" =~ :([0-9]+)[[:space:]] ]] || continue
            MarkUsedPort "$name" "${BASH_REMATCH[1]}"
        done < <(netstat -lnt 2>/dev/null || netstat -an 2>/dev/null || true)
    fi
}

NextPort() {
    local floor start=""
    local -A used=()

    floor="$(EnvStartingPort)"
    if [[ -n "${folder:-}" && "$folder" != "all" ]]; then
        if [[ "$folder" =~ ^[0-9]+$ && ${#EXTRA_ARGS[@]} -eq 0 ]]; then
            start="$folder"
        else
            Say bad "Nextport takes an optional start port."
            Say next "dc nextport"
            Say next "dc nextport 8080"
            exit 1
        fi
    elif [[ ${#EXTRA_ARGS[@]} -gt 1 ]]; then
        Say bad "Nextport takes an optional start port."
        Say next "dc nextport"
        Say next "dc nextport 8080"
        exit 1
    elif [[ ${#EXTRA_ARGS[@]} -eq 1 ]]; then
        start="${EXTRA_ARGS[0]}"
    fi
    if [[ -z "$start" ]]; then
        start="$floor"
    elif [[ ! "$start" =~ ^[0-9]+$ || "$start" -lt 1 || "$start" -gt 65535 ]]; then
        Say bad "Start port must be 1 to 65535."
        exit 1
    elif [[ "$start" -lt "$floor" ]]; then
        Say bad "Start port must be $floor or higher."
        Say info "Set STARTING_PORT in .env to change the floor."
        exit 1
    fi
    LoadEnvPorts used
    LoadListeningPorts used
    if TakeFreePort used "$start"; then
        # In a pipe or $(...), print the port alone so a script can use it.
        if [[ -t 1 ]]; then
            Say ok "${FREE_PORT}  ${e_dim}free in env files and listening ports${e_reset}"
        else
            printf '%s\n' "$FREE_PORT"
        fi
        return 0
    fi
    Say bad "No free port from $start to 65535."
    exit 1
}

# TakeFreePort <used map name> <start>: sets FREE_PORT to the first port from
# start that is not in the map and marks it used, so the next call skips it.
# Return 1 when none is free.
TakeFreePort() {
    local -n _tfp_used=$1
    local port
    for ((port = $2; port <= 65535; port++)); do
        [[ -n "${_tfp_used[$port]+x}" ]] && continue
        _tfp_used["$port"]=1
        FREE_PORT="$port"
        return 0
    done
    return 1
}

CheckPorts() {
    local key value name file dir prefix port to service notes count=0
    local -a rows=()
    local -A folder_of=() state_of=()

    # A key belongs to the service folder its prefix names: PAPERLESS_NGX_PORT_8000
    # is paperless-ngx.
    while IFS= read -r dir; do
        name="${dir%/}"
        name="${name##*/}"
        prefix="$(ServiceEnvPrefix "$name")"
        folder_of["$prefix"]="$name"
        state_of["$prefix"]="enabled"
        [[ -f "$dir/$COMPOSE_FILE" ]] || state_of["$prefix"]="disabled"
    done < <(ServiceDirs)

    while IFS= read -r file; do
        [[ -n "$file" && -f "$file" ]] || continue
        while IFS='=' read -r key value || [[ -n "$key" ]]; do
            key="${key//$'\r'/}"
            key="${key%"${key##*[![:space:]]}"}"
            [[ "$key" == *_PORT_* && "$key" != \#* ]] || continue
            prefix="${key%%_PORT_*}"
            prefix="${prefix^^}"
            [[ -n "$prefix" ]] || continue
            EnvRawValue "${value//$'\r'/}"
            rows+=("${ENV_RAW_TEXT}|${key}|${prefix}")
        done < "$file"
    done < <(AllEnvFiles)

    if [[ ${#rows[@]} -eq 0 ]]; then
        Say info "No _PORT_ entries in project or service env files."
        return
    fi
    printf "\n"
    TableNew "rrlll" "Port" "To" "Service" "Key" "Notes"
    while IFS='|' read -r port key prefix; do
        [[ -n "$key" ]] || continue
        count=$((count + 1))
        to="${key##*_PORT_}"
        service="${folder_of[$prefix]:-}"
        notes=""
        if [[ -z "$service" ]]; then
            TableRow "$port" "$to" "${e_dim}-${e_reset}" "$key" "${e_yellow}no service folder for ${prefix}${e_reset}"
        elif [[ "${state_of[$prefix]}" == disabled ]]; then
            TableRow "${e_dim}${port}${e_reset}" "${e_dim}${to}${e_reset}" "${e_dim}${service}${e_reset}" \
                "${e_dim}${key}${e_reset}" "${e_dim}disabled${e_reset}"
        else
            TableRow "$port" "$to" "$service" "$key" ""
        fi
    done < <(printf '%s\n' "${rows[@]}" | LC_ALL=C sort -t '|' -k1,1n -k2,2)
    TableEnd
    NextCmd "dc nextport"
    Foot "${count} port(s)    $NEXT_TEXT"
}


### Image listing and pull

# Tag is the text after the last colon that belongs to the repository,
# not a registry port. localhost:5000/nginx has no tag; nginx:1.25 does.
ImageTag() {
    local ref="$1"
    local base="${ref%%@*}"
    local repo="${base##*/}"
    local tag

    if [[ "$repo" == *:* ]]; then
        tag="${repo##*:}"
        if [ -n "$tag" ]; then
            printf '%s' "$tag"
            return
        fi
    fi

    if [ "$ref" != "$base" ]; then
        printf '%s' "digest"
        return
    fi

    printf '%s' "-"
}

ImageRefUnresolved() {
    local ref="$1"
    case "$ref" in
        *'$'*|*'{{'*|'>'*|'|'*|'*'*|'!'*|*' '*|*':') return 0 ;;
        *) return 1 ;;
    esac
}

CleanImageRef() {
    local val="$1"
    val="${val//$'\r'/}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"

    if [[ "$val" == \"* ]]; then
        val="${val:1}"
        val="${val%%\"*}"
    elif [[ "$val" == \'* ]]; then
        val="${val:1}"
        val="${val%%\'*}"
    else
        val="${val%%#*}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
    fi

    printf '%s' "$val"
}

# Expand $VAR, ${VAR}, ${VAR:-default}, and ${VAR-default} from loaded env
# values (EnvGet) into EXPANDED (no subshell).
ExpandComposeInto() {
    local _ecv_rest="$1" _ecv_out="" _ecv_def _ecv_match

    while [[ -n "$_ecv_rest" ]]; do
        if [[ "$_ecv_rest" == \$\$* ]]; then
            _ecv_out+='$'
            _ecv_rest="${_ecv_rest:2}"
            continue
        fi

        if [[ "$_ecv_rest" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)(:-)([^}]*)\} ]]; then
            _ecv_def="${BASH_REMATCH[3]}"
            _ecv_match="${BASH_REMATCH[0]}"
            EnvGet "${BASH_REMATCH[1]}"
            [[ -n "$ENV_GOT" ]] || ENV_GOT="$_ecv_def"
            _ecv_out+="$ENV_GOT"
            _ecv_rest="${_ecv_rest:${#_ecv_match}}"
            continue
        fi

        if [[ "$_ecv_rest" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)-([^}]*)\} ]]; then
            _ecv_def="${BASH_REMATCH[2]}"
            _ecv_match="${BASH_REMATCH[0]}"
            if EnvGet "${BASH_REMATCH[1]}"; then
                _ecv_out+="$ENV_GOT"
            else
                _ecv_out+="$_ecv_def"
            fi
            _ecv_rest="${_ecv_rest:${#_ecv_match}}"
            continue
        fi

        if [[ "$_ecv_rest" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)\} ]] || [[ "$_ecv_rest" =~ ^\$([A-Za-z_][A-Za-z0-9_]*) ]]; then
            _ecv_match="${BASH_REMATCH[0]}"
            EnvGet "${BASH_REMATCH[1]}"
            _ecv_out+="$ENV_GOT"
            _ecv_rest="${_ecv_rest:${#_ecv_match}}"
            continue
        fi

        _ecv_out+="${_ecv_rest:0:1}"
        _ecv_rest="${_ecv_rest:1}"
    done

    EXPANDED="$_ecv_out"
}

ParseImageStream() {
    local line val
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line//$'\r'/}"
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" =~ ^[[:space:]]*image:[[:space:]]*(.*)$ ]] || continue
        val="$(CleanImageRef "${BASH_REMATCH[1]}")"
        printf '%s\n' "$val"
    done
}

ExtractImageRefs() {
    ParseImageStream < "$1"
}

FileUsesExtends() {
    grep -Eq '^[[:space:]]*extends:' "$1"
}

ComposeConfigImages() {
    local file="$1"
    local output status err line
    err="$(mktemp)" || return 1

    output="$(RunOneCompose "$file" config --images 2>"$err")"
    status=$?
    if [ "$status" -eq 0 ]; then
        rm -f "$err"
        while IFS= read -r line || [ -n "$line" ]; do
            line="$(CleanImageRef "$line")"
            [ -n "$line" ] && printf '%s\n' "$line"
        done <<< "$output"
        return 0
    fi

    output="$(RunOneCompose "$file" config 2>"$err")"
    status=$?
    if [ "$status" -eq 0 ]; then
        rm -f "$err"
        printf '%s\n' "$output" | ParseImageStream
        return 0
    fi

    rm -f "$err"
    return 1
}

GetFileImages() {
    local file="$1"
    local -a refs=()
    local -A seen=()
    local img exp resolved line
    local unresolved=0
    local tried=0
    local ok=0
    local before=0
    local warn=0

    while IFS= read -r img || [ -n "$img" ]; do
        if [ -z "$img" ]; then
            unresolved=$((unresolved+1))
            continue
        fi
        ExpandComposeInto "$img"
        exp="$EXPANDED"
        case "$exp" in
            ""|~|null|Null|NULL) unresolved=$((unresolved+1)) ; continue ;;
        esac
        if ImageRefUnresolved "$exp"; then
            unresolved=$((unresolved+1))
            continue
        fi
        if [ -z "${seen[$exp]+x}" ]; then
            seen["$exp"]=1
            refs+=("$exp")
        fi
    done < <(ExtractImageRefs "$file")

    before=${#refs[@]}
    if [ "$unresolved" -gt 0 ] || FileUsesExtends "$file"; then
        tried=1
        if resolved="$(ComposeConfigImages "$file")"; then
            ok=1
            while IFS= read -r line || [ -n "$line" ]; do
                [ -z "$line" ] && continue
                if ImageRefUnresolved "$line"; then
                    continue
                fi
                case "$line" in
                    ""|~|null|Null|NULL) continue ;;
                esac
                if [ -z "${seen[$line]+x}" ]; then
                    seen["$line"]=1
                    refs+=("$line")
                fi
            done <<< "$resolved"
        fi
    fi

    if [ "$tried" -eq 1 ] && [ "$ok" -eq 0 ]; then
        warn=1
    fi
    if [ "$unresolved" -gt 0 ] && [ "${#refs[@]}" -le "$before" ]; then
        warn=1
    fi
    if [ "$warn" -eq 1 ]; then
        Say warn "Could not resolve every image in $(basename "$(dirname "$file")")/$(basename "$file")"
    fi

    if [ ${#refs[@]} -gt 0 ]; then
        printf '%s\n' "${refs[@]}"
    fi
}

NormalizeImageRef() {
    local ref="$1"
    ref="${ref#index.docker.io/}"
    ref="${ref#docker.io/}"
    if [[ "$ref" == library/* && "${ref#library/}" != */* ]]; then
        ref="${ref#library/}"
    fi
    if [[ "$ref" != *@* ]]; then
        local repo="${ref##*/}"
        if [[ "$repo" != *:* ]]; then
            ref="${ref}:latest"
        fi
    fi
    printf '%s' "$ref"
}

DigestListHas() {
    local list="$1"
    local needle="$2"
    [[ -n "$needle" && " $list " == *" $needle "* ]]
}

AddLocalDigest() {
    local key="$1"
    local digest="$2"
    local current="${LOCAL_IMAGE_DIGESTS[$key]:-}"
    DigestListHas "$current" "$digest" && return 0
    if [[ -n "$current" ]]; then
        LOCAL_IMAGE_DIGESTS["$key"]="$current $digest"
    else
        LOCAL_IMAGE_DIGESTS["$key"]="$digest"
    fi
}

RecordImageDigestLine() {
    local line="$1"
    local tags_json digests_json tag_item digest_item digest key
    [[ "$line" == *$'\t'* ]] || return 0
    tags_json="${line%%$'\t'*}"
    digests_json="${line#*$'\t'}"
    [[ -z "$tags_json" || "$tags_json" == "[]" || "$tags_json" == "null" ]] && return 0
    [[ -z "$digests_json" || "$digests_json" == "[]" || "$digests_json" == "null" ]] && return 0
    while IFS= read -r tag_item; do
        [[ -z "$tag_item" ]] && continue
        key="$(NormalizeImageRef "$tag_item")"
        while IFS= read -r digest_item; do
            digest="${digest_item#*@}"
            [[ "$digest" == sha256:* ]] || continue
            AddLocalDigest "$key" "$digest"
        done < <(printf '%s\n' "$digests_json" | grep -oE '"[^"]*"' | sed 's/^"//;s/"$//')
    done < <(printf '%s\n' "$tags_json" | grep -oE '"[^"]*"' | sed 's/^"//;s/"$//')
}

LoadLocalDigests() {
    local id line
    local -a ids=()
    local -A seen_ids=()
    unset LOCAL_IMAGE_DIGESTS
    declare -gA LOCAL_IMAGE_DIGESTS=()
    while IFS= read -r id; do
        [[ -z "$id" || -n "${seen_ids[$id]:-}" ]] && continue
        seen_ids["$id"]=1
        ids+=("$id")
    done < <(docker image ls -q --no-trunc 2>/dev/null || true)
    [[ ${#ids[@]} -eq 0 ]] && return 0
    while IFS= read -r line; do
        RecordImageDigestLine "$line"
    done < <(docker image inspect --format '{{json .RepoTags}}{{"\t"}}{{json .RepoDigests}}' "${ids[@]}" 2>/dev/null || true)
}

ParseRemoteDigestLines() {
    local line digest
    local -A seen=()
    while IFS= read -r line; do
        digest=""
        if [[ "$line" =~ ^[[:space:]]*Digest:[[:space:]]*(sha256:[a-f0-9]{64}) ]]; then
            digest="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ @sha256:([a-f0-9]{64}) ]]; then
            digest="sha256:${BASH_REMATCH[1]}"
        fi
        if [[ -n "$digest" && -z "${seen[$digest]:-}" ]]; then
            seen["$digest"]=1
            printf '%s\n' "$digest"
        fi
    done
}

RemoteManifestDigests() {
    local ref="$1"
    local out parsed="" err=""
    if out="$(docker buildx imagetools inspect "$ref" 2>&1)"; then
        parsed="$(printf '%s\n' "$out" | ParseRemoteDigestLines)"
    else
        err="$out"
    fi
    if [[ -z "$parsed" ]]; then
        if out="$(docker manifest inspect --verbose "$ref" 2>&1)"; then
            parsed="$(printf '%s\n' "$out" | ParseRemoteDigestLines)"
        else
            err="${err}"$'\n'"${out}"
        fi
    fi
    if [[ -n "$parsed" ]]; then
        printf '%s\n' "$parsed"
        return 0
    fi
    if [[ "$err" == *"not found"* || "$err" == *"manifest unknown"* || "$err" == *"no such manifest"* ]]; then
        return 2
    fi
    return 1
}

ImageNeedsPull() {
    local ref="$1"
    local key digest remote remotes remote_status=0
    if [[ "$ref" == *@sha256:* ]]; then
        digest="${ref##*@}"
        for key in "${!LOCAL_IMAGE_DIGESTS[@]}"; do
            DigestListHas "${LOCAL_IMAGE_DIGESTS[$key]}" "$digest" && return 1
        done
        docker image inspect "$digest" &>/dev/null && return 1
        return 0
    fi
    key="$(NormalizeImageRef "$ref")"
    digest="${LOCAL_IMAGE_DIGESTS[$key]:-}"
    if [[ -z "$digest" ]]; then
        return 0
    fi
    remotes="$(RemoteManifestDigests "$ref")" || remote_status=$?
    if [[ "$remote_status" -eq 2 ]]; then
        return 2
    fi
    if [[ "$remote_status" -ne 0 || -z "$remotes" ]]; then
        return 0
    fi
    while IFS= read -r remote; do
        [[ -n "$remote" ]] && DigestListHas "$digest" "$remote" && return 1
    done <<< "$remotes"
    return 0
}

PrintMissingTags() {
    local ref missing=0
    for ref in "$@"; do
        if [ "$(ImageTag "$ref")" = "-" ]; then
            missing=$((missing+1))
        fi
    done
    if [ "$missing" -gt 0 ]; then
        Say warn "${missing} image(s) have no tag and will pull as latest."
    fi
}

# Sets IMG_NAME to image ref $1 without its tag $2 (from ImageTag) or digest.
ImageName() {
    local base="${1%%@*}"
    IMG_NAME="$base"
    [[ "$2" != "-" && "$2" != "digest" ]] && IMG_NAME="${base%":$2"}"
    return 0
}

# Sets ELAPSED_TEXT to $1 seconds as "41s" or "1m 02s".
ElapsedText() {
    if (( $1 < 60 )); then
        ELAPSED_TEXT="${1}s"
    else
        printf -v ELAPSED_TEXT '%dm %02ds' $(($1 / 60)) $(($1 % 60))
    fi
}

ShowImages() {
    local mode="$1"
    local -a pull_refs=()
    local -a enabled_refs=()
    local -a disabled_refs=()
    local -a disabled_only_refs=()
    local -a chosen_refs=()
    local -A seen_pull=()
    local -A seen_enabled=()
    local -A seen_disabled=()
    local -A seen_row=()
    local count=0
    local found_file=0
    local failed=0
    local index=1
    local total=0
    local dir path path_lc state file img tag row_key
    local -a disp_path=() disp_state=() disp_tag=() disp_img=()
    local tag_width i
    local answer img_ref include_disabled=0 pull_enabled=0 arg foot untagged=0

    for arg in "${EXTRA_ARGS[@]}"; do
        case "$arg" in
            --pull) mode="pull" ;;
            -*)
                Say bad "Images takes an optional service and --pull."
                Say next "dc images plex"
                Say next "dc images plex --pull"
                exit 1
                ;;
            *)
                if [[ -n "${folder:-}" ]]; then
                    Say bad "Images takes one service."
                    exit 1
                fi
                folder="${arg,,}"
                ;;
        esac
    done
    while IFS= read -r dir; do
        path="$(basename "$dir")"
        path_lc="${path,,}"
        if [ -n "$folder" ] && [ "$folder" != "all" ] && [ "$path_lc" != "$folder" ]; then
            continue
        fi

        for state in Enabled Disabled; do
            if [ "$state" = "Enabled" ]; then
                file="${dir}${COMPOSE_FILE}"
            else
                file="${dir}${COMPOSE_FILE_DISABLED}"
            fi
            [ -f "$file" ] || continue
            found_file=1

            while IFS= read -r img; do
                [ -z "$img" ] && continue
                row_key="${path}|${state}|${img}"
                if [ -n "${seen_row[$row_key]+x}" ]; then
                    continue
                fi
                seen_row["$row_key"]=1
                tag="$(ImageTag "$img")"
                disp_path+=("$path")
                disp_state+=("$state")
                disp_tag+=("$tag")
                disp_img+=("$img")
                count=$((count+1))
                if [ -z "${seen_pull[$img]+x}" ]; then
                    seen_pull["$img"]=1
                    pull_refs+=("$img")
                fi
                if [ "$state" = "Enabled" ]; then
                    if [ -z "${seen_enabled[$img]+x}" ]; then
                        seen_enabled["$img"]=1
                        enabled_refs+=("$img")
                    fi
                elif [ -z "${seen_disabled[$img]+x}" ]; then
                    seen_disabled["$img"]=1
                    disabled_refs+=("$img")
                fi
            done < <(GetFileImages "$file")
        done
    done < <(ServiceDirs)

    if [ -n "$folder" ] && [ "$folder" != "all" ] && [ "$found_file" -eq 0 ]; then
        Say bad "Service does not exist."
        exit 1
    fi

    for img_ref in "${disabled_refs[@]}"; do
        if [ -z "${seen_enabled[$img_ref]+x}" ]; then
            disabled_only_refs+=("$img_ref")
        fi
    done

    printf "\n"
    if [[ "$count" -gt 0 ]]; then
        local -a en_idx=() dis_idx=()
        local idx svc note prev_svc=""
        local -A first_svc=()
        for i in "${!disp_path[@]}"; do
            if [[ "${disp_state[$i]}" == "Enabled" ]]; then
                en_idx+=("$i")
            else
                dis_idx+=("$i")
            fi
        done
        TableNew "llll" "Service" "Image" "Tag" "Notes"
        for idx in "${en_idx[@]}"; do
            path="${disp_path[$idx]}"
            img="${disp_img[$idx]}"
            tag="${disp_tag[$idx]}"
            ImageName "$img" "$tag"
            note=""
            if [[ "$tag" == "-" ]]; then
                tag="${e_yellow}(none)${e_reset}"
                note="${e_yellow}pulls as latest${e_reset}"
            elif [[ -n "${first_svc[$img]+x}" && "${first_svc[$img]}" != "$path" ]]; then
                note="${e_dim}also in ${first_svc[$img]}${e_reset}"
            fi
            [[ -n "${first_svc[$img]+x}" ]] || first_svc["$img"]="$path"
            # The service name is shown once per group of images.
            svc=""
            [[ "$path" != "$prev_svc" ]] && svc="${e_green}✔${e_reset} $path"
            prev_svc="$path"
            TableRow "$svc" "$IMG_NAME" "$tag" "$note"
        done
        [[ ${#en_idx[@]} -gt 0 && ${#dis_idx[@]} -gt 0 ]] && TableRule
        prev_svc=""
        for idx in "${dis_idx[@]}"; do
            path="${disp_path[$idx]}"
            tag="${disp_tag[$idx]}"
            ImageName "${disp_img[$idx]}" "$tag"
            [[ "$tag" == "-" ]] && tag="(none)"
            svc=""
            [[ "$path" != "$prev_svc" ]] && svc="○ $path"
            prev_svc="$path"
            TableRow "${e_dim}${svc}${e_reset}" "${e_dim}${IMG_NAME}${e_reset}" "${e_dim}${tag}${e_reset}" "${e_dim}disabled${e_reset}"
        done
        TableEnd
    fi

    for img_ref in "${pull_refs[@]}"; do
        [[ "$(ImageTag "$img_ref")" == "-" ]] && untagged=$((untagged + 1))
    done
    foot="${count} listed · ${#pull_refs[@]} unique"
    [[ "$untagged" -gt 0 ]] && foot+=" · ${e_yellow}${untagged} without a tag${e_reset}"
    [[ ${#disabled_only_refs[@]} -gt 0 ]] && foot+=" · ${e_dim}${#disabled_only_refs[@]} only in disabled services${e_reset}"

    if [ "$mode" != "pull" ]; then
        if [[ "$count" -gt 0 ]]; then
            NextCmd "dc images${folder:+ $folder} --pull"
            foot+="    $NEXT_TEXT"
        fi
        Foot "$foot"
        return 0
    fi
    Foot "$foot"

    if [ ${#enabled_refs[@]} -eq 0 ] && [ ${#disabled_only_refs[@]} -eq 0 ]; then
        Say info "No images to pull."
        return 0
    fi

    if NonInteractive; then
        if [ ${#enabled_refs[@]} -gt 0 ]; then
            pull_enabled=1
        fi
        Say info "Non-interactive: pulling enabled service images only."
    else
        if [ ${#enabled_refs[@]} -gt 0 ]; then
            if [ -n "$folder" ]; then
                pull_enabled=1
            else
                answer="$(Ask "Pull ${#enabled_refs[@]} unique image(s) from enabled services? [Y/n]")"
                if [[ -z "$answer" || "$answer" == [yY] ]]; then
                    pull_enabled=1
                fi
            fi
        fi

        if [ ${#disabled_only_refs[@]} -gt 0 ]; then
            if [ "$pull_enabled" -eq 1 ]; then
                answer="$(Ask "Also pull ${#disabled_only_refs[@]} image(s) from disabled services? [y/N]")"
            else
                answer="$(Ask "Pull ${#disabled_only_refs[@]} image(s) from disabled services? [y/N]")"
            fi
            if [[ "$answer" == [yY] ]]; then
                include_disabled=1
            fi
        fi
    fi

    if [ "$pull_enabled" -eq 1 ]; then
        chosen_refs=("${enabled_refs[@]}")
    fi
    if [ "$include_disabled" -eq 1 ]; then
        for img_ref in "${disabled_only_refs[@]}"; do
            chosen_refs+=("$img_ref")
        done
    fi

    if [ ${#chosen_refs[@]} -eq 0 ]; then
        Say info "No images to pull."
        return 0
    fi

    PrintMissingTags "${chosen_refs[@]}"

    if ! command -v docker >/dev/null 2>&1; then
        Say bad "docker is not available, cannot pull images."
        exit 1
    fi

    local -a stale_refs=()
    local -a missing_refs=()
    local -a check_pids=()
    local status_dir current_count stale_count missing_count max_checks=8
    local check_i result_line pull_status

    [[ -t 1 ]] || Say info "Checking ${#chosen_refs[@]} image(s) against the registry."
    LoadLocalDigests
    status_dir="$(mktemp -d)"
    check_i=0
    for img_ref in "${chosen_refs[@]}"; do
        if [[ -t 1 ]]; then
            printf "\r\033[K  %b·%b  Checking %d/%d against the registry" "$c_teal" "$c_reset" "$((check_i+1))" "${#chosen_refs[@]}"
        fi
        printf '%s\n' "$img_ref" > "$status_dir/$check_i.ref"
        (
            ImageNeedsPull "$img_ref"
            pull_status=$?
            if [[ "$pull_status" -eq 1 ]]; then
                echo current > "$status_dir/$check_i.result"
            elif [[ "$pull_status" -eq 2 ]]; then
                echo missing > "$status_dir/$check_i.result"
            else
                echo pull > "$status_dir/$check_i.result"
            fi
        ) &
        check_pids+=("$!")
        if [[ ${#check_pids[@]} -ge $max_checks ]]; then
            wait "${check_pids[0]}" || true
            check_pids=("${check_pids[@]:1}")
        fi
        check_i=$((check_i+1))
    done
    for check_i in "${check_pids[@]}"; do
        wait "$check_i" || true
    done

    current_count=0
    stale_count=0
    missing_count=0
    check_i=0
    for img_ref in "${chosen_refs[@]}"; do
        result_line="$(cat "$status_dir/$check_i.result" 2>/dev/null || echo pull)"
        if [[ "$result_line" == "current" ]]; then
            current_count=$((current_count+1))
        elif [[ "$result_line" == "missing" ]]; then
            missing_refs+=("$img_ref")
            missing_count=$((missing_count+1))
        else
            stale_refs+=("$img_ref")
            stale_count=$((stale_count+1))
        fi
        check_i=$((check_i+1))
    done
    rm -rf "$status_dir"
    [[ -t 1 ]] && printf "\r\033[K"

    if [[ "$stale_count" -eq 0 && "$missing_count" -eq 0 ]]; then
        Say ok "${current_count} image(s) already match the registry. Nothing to pull."
        return 0
    fi
    TableNew "lll" "Image" "Tag" "Status"
    for img_ref in "${stale_refs[@]}"; do
        tag="$(ImageTag "$img_ref")"
        ImageName "$img_ref" "$tag"
        [[ "$tag" == "-" ]] && tag="${e_yellow}(none)${e_reset}"
        TableRow "${e_yellow}↓${e_reset} $IMG_NAME" "$tag" "${e_yellow}update available${e_reset}"
    done
    for img_ref in "${missing_refs[@]}"; do
        tag="$(ImageTag "$img_ref")"
        ImageName "$img_ref" "$tag"
        TableRow "${e_yellow}!${e_reset} $IMG_NAME" "$tag" "${e_yellow}tag is no longer on the registry, kept on disk${e_reset}"
    done
    if [[ "$current_count" -gt 0 ]]; then
        TableRule
        TableRow "${e_green}✔${e_reset} ${e_dim}${current_count} more${e_reset}" "" "${e_green}current${e_reset}"
    fi
    TableEnd
    if [[ "$stale_count" -eq 0 ]]; then
        Say ok "Nothing to pull."
        return 0
    fi

    # Pull one image at a time. Docker's own output is kept in a file and shown
    # only for a pull that fails; a spinner with the elapsed time stands in for it.
    local pull_out pull_pid pull_start pull_rc spin='|/-\' tick=0
    local -a failed_refs=() failed_logs=()
    local line
    total=$stale_count
    index=1
    pull_out="$(mktemp)" || {
        Say bad "Could not create a temporary file."
        exit 1
    }
    TableNew "lllr" "#" "Image" "Result" "Time"
    for img_ref in "${stale_refs[@]}"; do
        pull_start=$SECONDS
        docker pull "$img_ref" >"$pull_out" 2>&1 &
        pull_pid=$!
        while kill -0 "$pull_pid" 2>/dev/null; do
            if [[ -t 2 ]]; then
                tick=$(( (tick + 1) % 4 ))
                ElapsedText $((SECONDS - pull_start))
                printf '\r\033[K  %b%s%b  %d/%d  %s  %b%s%b' "$c_teal" "${spin:tick:1}" "$c_reset" \
                    "$index" "$total" "$img_ref" "$c_dim" "$ELAPSED_TEXT" "$c_reset" >&2
            fi
            sleep 0.2
        done
        pull_rc=0
        wait "$pull_pid" || pull_rc=$?
        [[ -t 2 ]] && printf '\r\033[K' >&2
        ElapsedText $((SECONDS - pull_start))
        if [[ "$pull_rc" -eq 0 ]]; then
            TableRow "$index/$total" "${e_green}✔${e_reset} $img_ref" "${e_green}pulled${e_reset}" "$ELAPSED_TEXT"
        else
            TableRow "$index/$total" "${e_red}✘${e_reset} $img_ref" "${e_red}failed${e_reset}" "$ELAPSED_TEXT"
            failed=$((failed+1))
            failed_refs+=("$img_ref")
            failed_logs+=("$(tail -n 8 "$pull_out")")
        fi
        index=$((index+1))
    done
    rm -f "$pull_out"
    TableEnd
    for i in "${!failed_refs[@]}"; do
        local -a lines=()
        while IFS= read -r line; do
            [[ -n "$line" ]] && lines+=("$line")
        done <<< "${failed_logs[$i]}"
        Panel "$e_red" "${e_red}✘ ${failed_refs[$i]}${e_reset}" "${lines[@]}"
    done

    if [ "$failed" -gt 0 ]; then
        Say bad "$failed image(s) failed to pull."
        exit 1
    fi
    # Running containers keep the old image until they are created again.
    NextCmd "dc up ${folder:-all}"
    Foot "Pulled ${total} image(s) · ${current_count} already current    $NEXT_TEXT"
}

Key() {
    local ssh_dir priv="" pub host name comment created=0 shown import_cmd copy_cmd quoted answer
    Banner "host add"
    if [[ -z "${HOME:-}" ]]; then
        Say bad "HOME is not set."
        exit 1
    fi
    host="${EXTRA_ARGS[0]:-}"
    if [[ -z "$host" && -n "${folder:-}" ]]; then
        host="$folder"
    fi
    if [[ ${#EXTRA_ARGS[@]} -gt 1 ]] || { [[ -n "$host" ]] && ! MoveHostOk "$host"; }; then
        Say bad "Host add takes an optional host."
        Say next "dc host add"
        Say next "dc host add root@other-host"
        exit 1
    fi
    if [[ -n "$host" ]]; then
        RememberHost "$host" || Say warn "Could not remember a short name for $host."
    fi
    if ! command -v ssh-keygen >/dev/null 2>&1; then
        Say bad "ssh-keygen is required."
        exit 1
    fi
    ssh_dir="$HOME/.ssh"
    for name in id_ed25519 id_ecdsa id_rsa; do
        if [[ -f "$ssh_dir/$name" ]]; then
            priv="$ssh_dir/$name"
            break
        fi
    done
    if [[ -z "$priv" ]]; then
        if [[ -e "$ssh_dir/id_ed25519.pub" ]]; then
            Say bad "A public key exists without its private key."
            exit 1
        fi
        mkdir -p "$ssh_dir" || exit 1
        chmod 700 "$ssh_dir" || exit 1
        comment="compose@$(hostname 2>/dev/null || printf 'compose')"
        if ! ssh-keygen -q -t ed25519 -f "$ssh_dir/id_ed25519" -N "" -C "$comment" </dev/null; then
            Say bad "Could not create the key."
            exit 1
        fi
        priv="$ssh_dir/id_ed25519"
        created=1
    fi
    if [[ ! -s "$priv.pub" ]]; then
        if ! ssh-keygen -y -P "" -f "$priv" >"$priv.pub" 2>/dev/null </dev/null; then
            Say bad "No public key next to $priv."
            exit 1
        fi
        chmod 644 "$priv.pub" || exit 1
    fi
    IFS= read -r pub <"$priv.pub" || exit 1
    pub="${pub//$'\r'/}"
    if [[ ! "$pub" =~ ^ssh-(ed25519|rsa|ecdsa)[[:space:]]+[A-Za-z0-9+/=]+ ]]; then
        Say bad "Public key looks wrong."
        exit 1
    fi
    if [[ "$priv" == "$HOME/"* ]]; then
        shown="~/${priv#"$HOME/"}"
    else
        shown="$priv"
    fi
    if [[ "$created" -eq 1 ]]; then
        Say ok "Created $shown."
        Say info "Passphrase is empty, so dc move can use it."
    else
        Say ok "Using $shown."
        if ! ssh-keygen -y -P "" -f "$priv" >/dev/null 2>&1 </dev/null; then
            Say warn "This key has a passphrase. Run ssh-add $shown before dc move."
        fi
    fi
    if [[ "$pub" == *"'"* || "$pub" == *\\* ]]; then
        printf -v quoted '%q' "$pub"
        import_cmd="mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s\\n' ${quoted} >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    else
        import_cmd="mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s\\n' '${pub}' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    fi
    if [[ -z "$host" ]]; then
        printf -v copy_cmd 'ssh-copy-id -i %q user@other-host' "$priv.pub"
        Say info "On the other host, run:"
        printf '\n%s\n\n' "$import_cmd"
        Say info "From this host, confirm the host once and enter the password once:"
        printf '\n%s\n\n' "$copy_cmd"
        return 0
    fi
    if ! command -v ssh-copy-id >/dev/null 2>&1; then
        Say warn "ssh-copy-id is not installed."
        Say info "On the other host, run:"
        printf '\n%s\n\n' "$import_cmd"
        return 0
    fi
    answer="$(Ask "Install this key on $host? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Leaving $host unchanged."
        Say info "On the other host, run:"
        printf '\n%s\n\n' "$import_cmd"
        return 0
    fi
    if ! ssh-copy-id -i "$priv.pub" "$host"; then
        Say bad "Could not install the key on $host."
        Say info "On the other host, run:"
        printf '\n%s\n\n' "$import_cmd"
        exit 1
    fi
    if ! ssh -T -o BatchMode=yes -o ConnectTimeout=20 -o GSSAPIAuthentication=no -o PreferredAuthentications=publickey "$host" true; then
        Say bad "dc move cannot connect to $host yet."
        exit 1
    fi
    Say ok "$host accepts this key. dc move can connect."
}

# Host add [user@host] | Host list
Host() {
    local sub="${EXTRA_ARGS[0]:-list}"
    case "$sub" in
        add)
            EXTRA_ARGS=("${EXTRA_ARGS[@]:1}")
            Key
            ;;
        list)
            if [[ ${#EXTRA_ARGS[@]} -gt 1 ]]; then
                Say bad "Host list takes no arguments."
                exit 1
            fi
            Hosts
            ;;
        *)
            Say bad "Use host add or host list."
            Say next "dc host add root@other-host"
            Say next "dc host list"
            exit 1
            ;;
    esac
}

Setup() {
    case "${EXTRA_ARGS[0]:-bashrc}" in
        bashrc) PrintBashrc ;;
        *)
            Say bad "Use setup or setup bashrc."
            Say next "dc setup"
            exit 1
            ;;
    esac
}

BashrcSourceLine() {
    printf 'source %q\n' "$SCRIPT_WORKING_DIR/dc.bash"
}

BashrcHasSource() {
    local file="$1" line="$2" want raw path
    want="${line#source }"
    [[ -f "$file" ]] || return 1
    while IFS= read -r raw || [[ -n "$raw" ]]; do
        raw="${raw%$'\r'}"
        raw="${raw#"${raw%%[![:space:]]*}"}"
        raw="${raw%"${raw##*[![:space:]]}"}"
        [[ -z "$raw" || "$raw" == \#* ]] && continue
        [[ "$raw" == "$line" ]] && return 0
        case "$raw" in
            source\ *|.\ *)
                path="${raw#source }"
                [[ "$raw" == .\ * ]] && path="${raw#. }"
                path="${path#"${path%%[![:space:]]*}"}"
                if [[ "$path" == \"*\" && "$path" == *\" ]]; then
                    path="${path:1:${#path}-2}"
                elif [[ "$path" == \'*\' && "$path" == *\' ]]; then
                    path="${path:1:${#path}-2}"
                fi
                [[ "$path" == "$SCRIPT_WORKING_DIR/dc.bash" || "$path" == "$want" ]] && return 0
                ;;
        esac
    done < "$file"
    return 1
}

ScheduleAllowed() {
    [[ -n "$1" ]] && ActionHasFlag "$1" j && [[ "$ACT_FLAGS" != *h* ]]
}

# ScheduleMarker <action> [options...]
ScheduleMarker() {
    local IFS=' '
    printf 'compose-schedule:%s' "$*"
}

# Sets SCHED_ACTION and SCHED_OPTS from a managed crontab line. Exit 1 otherwise.
ScheduleParseLine() {
    local tail
    SCHED_ACTION="" SCHED_OPTS=""
    [[ "$1" == *" # compose-schedule:"* ]] || return 1
    tail="${1##* # compose-schedule:}"
    tail="${tail%"${tail##*[![:space:]]}"}"
    SCHED_ACTION="${tail%% *}"
    [[ "$tail" == *" "* ]] && SCHED_OPTS="${tail#* }"
    [[ -n "$SCHED_ACTION" ]]
}

# Old action name → "new_action option". Exit 1 when not renamed.
# Schedules use it to rewrite crontab lines; dispatch uses it to point at the new name.
ActionRenamed() {
    case "$1" in
        pull) printf 'images --pull' ;;
        hosts) printf 'host list' ;;
        version) printf 'update --check' ;;
        repull) printf 'update --force' ;;
        restore) printf 'tidy --undo' ;;
        key) printf 'host add' ;;
        bashrc) printf 'setup' ;;
        *) return 1 ;;
    esac
}

ScheduleLogDir() {
    printf '%s/.logs' "$SCRIPT_WORKING_DIR"
}

ScheduleLogFile() {
    printf '%s/schedule-%s.log' "$(ScheduleLogDir)" "$1"
}

# Scheduled runs append to one log per action, so each run is stamped:
#   ══ 2026-12-03 Thu ═══…            before the first run of a new day
#   ▶ 2026-12-03 Thu 04:00:01 · images --pull
#   …output…
#   ■ ok · 42s                        or ■ exit 1 · 3s, ■ 2 errors · 3s
# dc schedule logs reads these lines to split runs by day.
SCHED_RULE_W=56

# Prints $2 copies of $1.
Rule() {
    local bar
    printf -v bar '%*s' "$2" ''
    printf '%s' "${bar// /$1}"
}

# Prints seconds as 42s, 3m 12s, or 1h 4m.
RunDuration() {
    local s="$1"
    (( s < 0 )) && s=0
    if (( s < 60 )); then
        printf '%ds' "$s"
    elif (( s < 3600 )); then
        printf '%dm %ds' $((s / 60)) $((s % 60))
    else
        printf '%dh %dm' $((s / 3600)) $((s % 3600 / 60))
    fi
}

# Runs before anything prints. Stamps the run when COMPOSE_NONINTERACTIVE=1 (cron)
# and stdout is not a terminal, and ends it with ScheduleRunEnd on exit.
ScheduleRunStart() {
    local now day stamp label out mtime mday=""
    [[ "${COMPOSE_NONINTERACTIVE:-0}" == 1 && ! -t 1 ]] || return 0
    [[ "${action,,}" == "receive" ]] && return 0
    printf -v now '%(%s)T' -1
    if [[ "${COMPOSE_RUN_START:-}" =~ ^[0-9]+$ ]]; then
        # update relaunched itself: the first process wrote the ▶ line.
        RUN_START="$COMPOSE_RUN_START"
        unset COMPOSE_RUN_START
    else
        RUN_START="$now"
        label="${action,,}"
        [[ -n "${folder:-}" ]] && label+=" $folder"
        [[ ${#EXTRA_ARGS[@]} -gt 0 ]] && label+=" ${EXTRA_ARGS[*]}"
        printf -v day '%(%Y-%m-%d %a)T' "$now"
        printf -v stamp '%(%Y-%m-%d %a %H:%M:%S)T' "$now"
        # The log's last write tells whether this is the day's first run.
        if out="$(readlink "/proc/$$/fd/1" 2>/dev/null)" && [[ -f "$out" ]]; then
            mtime="$(stat -c %Y "$out" 2>/dev/null)" || mtime=""
            [[ "$mtime" =~ ^[0-9]+$ ]] && printf -v mday '%(%Y-%m-%d %a)T' "$mtime"
            if [[ ! -s "$out" || ( -n "$mday" && "$mday" != "$day" ) ]]; then
                printf "\n%b══ %s %s%b\n" "$c_bold" "$day" "$(Rule ═ $((SCHED_RULE_W - ${#day} - 4)))" "$c_reset"
            fi
        fi
        printf "\n%b▶ %s · %s%b\n" "${c_bold}${c_teal}" "$stamp" "$label" "$c_reset"
    fi
    trap 'ScheduleRunEnd "$?"' EXIT
}

# Readers treat a ■ line starting with "ok" as ✔ and anything else as ✘.
ScheduleRunEnd() {
    local code="$1" errors="${RUN_ERRORS:-0}" now took
    printf -v now '%(%s)T' -1
    took="$(RunDuration $((now - RUN_START)))"
    if [[ "$code" != 0 ]]; then
        printf "%b■ exit %s · %s%b\n" "$c_red" "$code" "$took" "$c_reset"
    elif (( errors == 1 )); then
        printf "%b■ 1 error · %s%b\n" "$c_red" "$took" "$c_reset"
    elif (( errors > 1 )); then
        printf "%b■ %d errors · %s%b\n" "$c_red" "$errors" "$took" "$c_reset"
    else
        printf "%b■ ok · %s%b\n" "$c_green" "$took" "$c_reset"
    fi
}

# Prints the log path a crontab line appends to (">>'path'"). Exit 1 if none.
ScheduleLineLog() {
    local log="$1"
    [[ "$log" == *" >>'"*"' 2>&1"* ]] || return 1
    log="${log#* >>\'}"
    log="${log%%\' 2>&1*}"
    log="${log//\'\\\'\'/\'}"
    printf '%s' "$log"
}

# Offers to point jobs that still log to the old logs/ folder at .logs/, and moves their files.
ScheduleMoveLogs() {
    local line old_dir new_dir old_q new_q answer changed=0 f
    local -a lines=() out=()
    old_dir="$SCRIPT_WORKING_DIR/logs"
    new_dir="$(ScheduleLogDir)"
    old_q=">>$(CronQuote "$old_dir/schedule-")"
    old_q="${old_q%\'}"
    new_q=">>$(CronQuote "$new_dir/schedule-")"
    new_q="${new_q%\'}"
    while IFS= read -r line || [[ -n "$line" ]]; do
        lines+=("$line")
        [[ "$line" == *" # compose-schedule:"* && "$line" == *"$old_q"* ]] && changed=$((changed + 1))
    done < <(ReadCrontab)
    [[ "$changed" -gt 0 ]] || return 0
    Say warn "$changed schedule(s) still log to $old_dir."
    answer="$(Ask "Move them to $new_dir? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left those logs in $old_dir."
        return 0
    fi
    mkdir -p "$new_dir" || {
        Say bad "Could not create $new_dir."
        return 1
    }
    for line in "${lines[@]}"; do
        if [[ "$line" == *" # compose-schedule:"* ]]; then
            line="${line/"$old_q"/"$new_q"}"
        fi
        out+=("$line")
    done
    if ! printf '%s\n' "${out[@]}" | WriteCrontab; then
        Say bad "Could not update crontab."
        exit 1
    fi
    for f in "$old_dir"/schedule-*.log; do
        [[ -f "$f" ]] || continue
        if [[ -e "$new_dir/${f##*/}" ]]; then
            cat "$f" >>"$new_dir/${f##*/}" && rm -f "$f"
        else
            mv -- "$f" "$new_dir/"
        fi
    done
    rmdir "$old_dir" 2>/dev/null || true
    Say ok "Moved $changed schedule log(s) to $new_dir."
}

CronQuote() {
    local s="$1"
    printf "'%s'" "${s//\'/\'\\\'\'}"
}

ScheduleCronExprOk() {
    local field
    [[ $# -eq 5 ]] || return 1
    for field in "$@"; do
        [[ "$field" =~ ^[0-9A-Za-z*/,-]+$ ]] || return 1
    done
    return 0
}

ReadCrontab() {
    crontab -l 2>/dev/null || true
}

WriteCrontab() {
    local tmp
    tmp="$(mktemp)" || return 1
    cat >"$tmp" || {
        rm -f "$tmp"
        return 1
    }
    crontab "$tmp"
    local status=$?
    rm -f "$tmp"
    return "$status"
}

# ScheduleLine <action> <option count> [options...] <five cron fields>
ScheduleLine() {
    local action="$1" nopts="$2"
    shift 2
    local -a opts=("${@:1:$nopts}")
    shift "$nopts"
    local expr="$*"
    local bash_bin log marker opt opt_part=""
    bash_bin="$(command -v bash)"
    [[ -n "$bash_bin" ]] || bash_bin="/bin/bash"
    log="$(ScheduleLogFile "$action")"
    marker="$(ScheduleMarker "$action" "${opts[@]}")"
    if [[ ${#opts[@]} -gt 0 ]]; then
        opt_part=" --"
        for opt in "${opts[@]}"; do
            opt_part+=" $(CronQuote "$opt")"
        done
    fi
    printf '%s cd %s && COMPOSE_NONINTERACTIVE=1 %s %s -e %s -a %s%s >>%s 2>&1 # %s\n' \
        "$expr" \
        "$(CronQuote "$SCRIPT_WORKING_DIR")" \
        "$(CronQuote "$bash_bin")" \
        "$(CronQuote "$SCRIPT_PATH")" \
        "$(CronQuote "$envFile")" \
        "$(CronQuote "$action")" \
        "$opt_part" \
        "$(CronQuote "$log")" \
        "$marker"
}

# Rewrites one old-name crontab line to its new action. Prints the new line.
ScheduleRewriteLine() {
    local line="$1" old="$2" new_action="$3" new_opt="$4" out
    out="${line/" -a $(CronQuote "$old") "/" -a $(CronQuote "$new_action") -- $(CronQuote "$new_opt") "}"
    [[ "$out" != "$line" ]] || return 1
    out="${out/"/schedule-$old.log"/"/schedule-$new_action.log"}"
    out="${out% # compose-schedule:*} # $(ScheduleMarker "$new_action" "$new_opt")"
    printf '%s\n' "$out"
}

# Offers to rewrite crontab lines that still use renamed actions.
ScheduleMigrate() {
    local line renamed new_action new_opt answer changed=0 new_line
    local -a lines=() stale=() targets=()
    local -A taken=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        lines+=("$line")
        ScheduleParseLine "$line" && taken["$SCHED_ACTION"]=1
    done < <(ReadCrontab)
    for line in "${lines[@]}"; do
        ScheduleParseLine "$line" || continue
        ScheduleAllowed "$SCHED_ACTION" && continue
        if renamed="$(ActionRenamed "$SCHED_ACTION")"; then
            new_action="${renamed%% *}"
            if [[ -n "${taken[$new_action]+x}" ]]; then
                Say warn "$SCHED_ACTION is now $renamed, and $new_action is already scheduled."
                Say next "dc schedule remove $SCHED_ACTION"
                continue
            fi
            stale+=("$SCHED_ACTION")
            targets+=("$renamed")
            Say warn "$SCHED_ACTION is now $renamed."
        else
            Say warn "$SCHED_ACTION is no longer an action."
            Say next "dc schedule remove $SCHED_ACTION"
        fi
    done
    [[ ${#stale[@]} -gt 0 ]] || return 0
    answer="$(Ask "Rewrite ${#stale[@]} old schedule(s) to the new names? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left crontab unchanged."
        return 0
    fi
    local -a out=()
    local i
    for line in "${lines[@]}"; do
        if ScheduleParseLine "$line"; then
            for i in "${!stale[@]}"; do
                [[ "$SCHED_ACTION" == "${stale[$i]}" ]] || continue
                new_action="${targets[$i]%% *}"
                new_opt="${targets[$i]#* }"
                if new_line="$(ScheduleRewriteLine "$line" "${stale[$i]}" "$new_action" "$new_opt")"; then
                    line="$new_line"
                    changed=$((changed + 1))
                else
                    Say warn "Could not rewrite the ${stale[$i]} line. Remove it and add it again."
                fi
                break
            done
        fi
        out+=("$line")
    done
    [[ "$changed" -gt 0 ]] || return 0
    if ! printf '%s\n' "${out[@]}" | WriteCrontab; then
        Say bad "Could not update crontab."
        exit 1
    fi
    Say ok "Rewrote $changed schedule(s)."
}

# Loads managed crontab lines into SCHED_LINES after migrate prompts.
ScheduleLoadLines() {
    local line
    local -a lines=()
    SCHED_LINES=()
    while IFS= read -r line; do
        [[ "$line" == *" # compose-schedule:"* ]] || continue
        lines+=("$line")
    done < <(ReadCrontab)
    if [[ ${#lines[@]} -eq 0 ]]; then
        return 0
    fi
    ScheduleMigrate
    ScheduleMoveLogs
    while IFS= read -r line; do
        [[ "$line" == *" # compose-schedule:"* ]] || continue
        SCHED_LINES+=("$line")
    done < <(ReadCrontab)
}

ScheduleJobLog() {
    local line="$1" action="$2" log
    if log="$(ScheduleLineLog "$line")"; then
        printf '%s' "$log"
        return 0
    fi
    ScheduleLogFile "$action"
}

ScheduleList() {
    local line expr count=0 label log dir default_dir elsewhere=0

    ScheduleLoadLines
    if [[ ${#SCHED_LINES[@]} -eq 0 ]]; then
        Say info "No scheduled actions."
        Say next "dc schedule add images --pull 0 4 '*' '*' '*'"
        return 0
    fi
    default_dir="$(ScheduleLogDir)"
    TableNew "lll" "Action" "When" "Notes"
    for line in "${SCHED_LINES[@]}"; do
        ScheduleParseLine "$line" || continue
        label="$SCHED_ACTION"
        [[ -n "$SCHED_OPTS" ]] && label+=" $SCHED_OPTS"
        expr="${line%% cd *}"
        expr="${expr%"${expr##*[![:space:]]}"}"
        if ScheduleAllowed "$SCHED_ACTION"; then
            TableRow "${e_green}✔${e_reset} $label" "$expr" ""
        else
            TableRow "${e_red}✘${e_reset} $label" "$expr" "${e_red}this action can no longer be scheduled${e_reset}"
        fi
        log="$(ScheduleJobLog "$line" "$SCHED_ACTION")"
        dir="${log%/*}"
        [[ -n "$dir" && "$dir" != "$log" ]] || dir="$default_dir"
        [[ "$dir" == "$default_dir" ]] || elsewhere=$((elsewhere + 1))
        count=$((count + 1))
    done
    printf "\n"
    TableEnd
    NextCmd "dc schedule logs"
    if [[ "$elsewhere" -gt 0 ]]; then
        Foot "$count scheduled action(s) · ${e_dim}logs in $default_dir · $elsewhere elsewhere${e_reset}    $NEXT_TEXT"
    else
        Foot "$count scheduled action(s) · ${e_dim}logs in ${default_dir}${e_reset}    $NEXT_TEXT"
    fi
}

# Sets SCHED_TODAY and SCHED_YESTERDAY (YYYY-MM-DD). Yesterday is taken from
# noon before today's midnight, so a 23- or 25-hour day does not skip it.
ScheduleDays() {
    local now h m s
    printf -v now '%(%s)T' -1
    printf -v SCHED_TODAY '%(%Y-%m-%d)T' "$now"
    printf -v h '%(%H)T' "$now"
    printf -v m '%(%M)T' "$now"
    printf -v s '%(%S)T' "$now"
    printf -v SCHED_YESTERDAY '%(%Y-%m-%d)T' $((now - 10#$h * 3600 - 10#$m * 60 - 10#$s - 43200))
}

# Sets LAST_MARK (colored) and LAST_TEXT for the newest ▶ run in log $1.
ScheduleLastRun() {
    local log="$1" out d wd t foot
    LAST_MARK="${c_dim}·${c_reset}" LAST_TEXT="never"
    [[ -s "$log" ]] || return 0
    out="$(awk -v esc='\033' '
        { p = $0; gsub(esc "\\[[0-9;]*m", "", p) }
        p ~ /^▶ [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] / {
            split(p, f, " "); d = f[2]; wd = f[3]; t = substr(f[4], 1, 5); foot = ""; n++; next
        }
        p ~ /^■ / && n { foot = p; sub(/^■ /, "", foot); next }
        !n && p ~ /[^ \t]/ { old = 1 }
        END { if (n) print d "|" wd "|" t "|" foot; else if (old) print "old" }
    ' "$log")"
    if [[ "$out" == old ]]; then
        LAST_TEXT="no run times yet"
        return 0
    fi
    [[ -n "$out" ]] || return 0
    IFS='|' read -r d wd t foot <<< "$out"
    if [[ "$d" == "$SCHED_TODAY" ]]; then
        LAST_TEXT="today $t"
    elif [[ "$d" == "$SCHED_YESTERDAY" ]]; then
        LAST_TEXT="yesterday $t"
    else
        LAST_TEXT="$wd $d $t"
    fi
    case "$foot" in
        ok*) LAST_MARK="${c_green}✔${c_reset}" ;;
        "") LAST_MARK="${c_yellow}?${c_reset}" ;;
        *) LAST_MARK="${c_red}✘${c_reset}" ;;
    esac
}

# Table of scheduled jobs: action, when, last run, and log file.
ScheduleLogsTable() {
    local line expr count=0 label log base dir default_dir i
    local -a labels=() whens=() marks=() lasts=() bases=() actions=()
    local -A dir_count=()
    local -a dir_order=()

    ScheduleLoadLines
    if [[ ${#SCHED_LINES[@]} -eq 0 ]]; then
        Say info "No scheduled actions."
        Say next "dc schedule add images --pull 0 4 '*' '*' '*'"
        return 0
    fi
    ScheduleDays
    default_dir="$(ScheduleLogDir)"
    for line in "${SCHED_LINES[@]}"; do
        ScheduleParseLine "$line" || continue
        label="$SCHED_ACTION"
        [[ -n "$SCHED_OPTS" ]] && label+=" $SCHED_OPTS"
        expr="${line%% cd *}"
        expr="${expr%"${expr##*[![:space:]]}"}"
        log="$(ScheduleJobLog "$line" "$SCHED_ACTION")"
        base="${log##*/}"
        dir="${log%/*}"
        [[ -n "$dir" && "$dir" != "$log" ]] || dir="$default_dir"
        ScheduleLastRun "$log"
        actions+=("$SCHED_ACTION")
        labels+=("$label")
        whens+=("$expr")
        marks+=("$LAST_MARK")
        lasts+=("$LAST_TEXT")
        bases+=("$base")
        if [[ -z "${dir_count[$dir]+x}" ]]; then
            dir_order+=("$dir")
            dir_count["$dir"]=1
        else
            dir_count["$dir"]=$((dir_count["$dir"] + 1))
        fi
        count=$((count + 1))
    done
    printf "\n"
    TableNew "llll" "Action" "When" "Last run" "Log"
    for ((i = 0; i < count; i++)); do
        printf -v label '%b' "${marks[$i]}"
        TableRow "${e_teal}${labels[$i]}${e_reset}" "${whens[$i]}" "$label ${lasts[$i]}" "${e_dim}${bases[$i]}${e_reset}"
    done
    TableEnd
    Foot "$count scheduled action(s) · ${e_dim}dc schedule logs ${actions[0]} shows its runs by day${e_reset}"
    for dir in "${dir_order[@]}"; do
        if [[ "$dir" == "$default_dir" ]]; then
            Foot "${e_dim}${dir}${e_reset}"
        else
            Foot "${e_dim}${dir} (${dir_count[$dir]})${e_reset}"
        fi
    done
}

# ScheduleLogView <log> <runs to show, 0 = all> <action>
# Prints runs under a heading per day, each with its time and result.
# Output from before run times were logged is shown under its own heading.
ScheduleLogView() {
    local log="$1" want="$2" act="$3"
    ScheduleDays
    awk -v want="$want" -v act="$act" -v tail_n=40 \
        -v today="$SCHED_TODAY" -v yesterday="$SCHED_YESTERDAY" \
        -v esc='\033' -v dim="$c_dim" -v bold="$c_bold" -v teal="$c_teal" \
        -v green="$c_green" -v red="$c_red" -v yellow="$c_yellow" -v reset="$c_reset" '
        function plain(s) { gsub(esc "\\[[0-9;]*m", "", s); return s }
        function blank(s) { return s !~ /[^ \t\r]/ }
        function rule(n,   r) { r = ""; while (n-- > 0) r = r "─"; return r }
        function heading(rel, txt,   n) {
            n = 40 - length(txt) - (rel != "" ? length(rel) + 3 : 0)
            if (n < 4) n = 4
            print ""
            if (rel != "")
                print "  " dim "── " reset bold teal rel reset dim " · " reset bold txt reset " " dim rule(n) reset
            else
                print "  " dim "── " reset bold txt reset " " dim rule(n) reset
        }
        function result(s,   d) {
            if (s ~ /^ok/) {
                d = s; sub(/^ok · /, "", d)
                return green "✔" reset " " d
            }
            if (s == "") return yellow "?" reset " unfinished"
            return red "✘" reset " " s
        }
        function body(   line) {
            if (blank(p)) { if (!lead) pend = 1; return }
            # The action banner repeats the ▶ line, so drop it.
            if (lead && p ~ /^ [^ ]/ && p ~ /━━━━━━━━$/) { lead = 0; return }
            lead = 0
            if (pend) { print "  " dim "│" reset; pend = 0 }
            line = $0
            sub(/\r$/, "", line)
            sub(/^  /, "", line)
            print "  " dim "│" reset "  " line
        }
        NR == FNR {
            p = plain($0)
            if (p ~ HDR) { runs++; next }
            if (runs && p ~ /^■ /) { ft = p; sub(/^■ /, "", ft); foot[runs] = ft; next }
            if (!runs && !blank(p) && p !~ DAY) old++
            next
        }
        FNR == 1 {
            first = (want > 0) ? runs - want + 1 : 1
            if (first < 1) first = 1
            showold = old && (want == 0 || runs == 0)
            oldfrom = (want == 0) ? 1 : old - tail_n + 1
        }
        {
            p = plain($0)
            if (p ~ HDR) {
                r++
                show = (r >= first)
                if (!show) next
                split(p, f, " ")
                if (f[2] != lastday) {
                    lastday = f[2]
                    heading(f[2] == today ? "Today" : (f[2] == yesterday ? "Yesterday" : ""), f[3] " " f[2])
                } else {
                    print ""
                }
                print "  " bold substr(f[4], 1, 5) reset "  " result(foot[r])
                lead = 1; pend = 0
                next
            }
            if (p ~ DAY) next
            if (r == 0) {
                if (!showold) next
                if (!blank(p)) oi++
                if (oi < oldfrom || oi == 0) next
                if (!oldhead) {
                    oldhead = 1
                    print ""
                    print "  " dim "── earlier, no run times " rule(16) reset
                    lead = 0; pend = 0
                }
                body()
                next
            }
            if (!show || p ~ /^■ /) next
            body()
        }
        END {
            if (!runs && !old) {
                print "  " teal "·" reset "  Nothing logged yet."
                exit
            }
            print ""
            if (want && runs > want)
                print "  " teal "·" reset "  last " want " of " runs " runs · dc schedule logs " act " --all"
            else if (want && runs && old)
                print "  " teal "·" reset "  older output has no run times · dc schedule logs " act " --all"
            else if (want && !runs && old > tail_n)
                print "  " teal "·" reset "  last " tail_n " lines, no run times yet · dc schedule logs " act " --all"
        }
    ' HDR='^▶ [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] ' DAY='^══ [0-9][0-9][0-9][0-9]-' "$log" "$log"
}

# ScheduleLogsShow <action> [N|--all]: the last N runs (default 10) of one job.
ScheduleLogsShow() {
    local action="${1,,}" arg want=10 line log="" label="" expr=""
    shift
    for arg in "$@"; do
        if [[ "$arg" == --all ]]; then
            want=0
        elif [[ "$arg" =~ ^[0-9]+$ ]] && (( 10#$arg > 0 )); then
            want=$((10#$arg))
        else
            Say bad "Logs takes a number of runs or --all."
            Say next "dc schedule logs $action 30"
            Say next "dc schedule logs $action --all"
            exit 1
        fi
    done
    if [[ ! "$action" =~ ^[a-z0-9-]+$ ]]; then
        Say bad "Logs needs a scheduled action name."
        Say next "dc schedule logs images"
        exit 1
    fi
    ScheduleLoadLines
    for line in "${SCHED_LINES[@]}"; do
        ScheduleParseLine "$line" || continue
        [[ "$SCHED_ACTION" == "$action" ]] || continue
        label="$SCHED_ACTION"
        [[ -n "$SCHED_OPTS" ]] && label+=" $SCHED_OPTS"
        expr="${line%% cd *}"
        expr="${expr%"${expr##*[![:space:]]}"}"
        log="$(ScheduleJobLog "$line" "$SCHED_ACTION")"
        break
    done
    if [[ -z "$log" ]]; then
        log="$(ScheduleLogFile "$action")"
        if [[ ! -f "$log" ]]; then
            Say bad "No schedule for $action."
            Say next "dc schedule logs"
            exit 1
        fi
        label="$action"
        Say warn "$action is not scheduled. Showing its old log."
    fi
    if [[ -n "$expr" ]]; then
        printf "  %b%s%b  %b%s%b\n" "$c_teal" "$label" "$c_reset" "$c_dim" "$expr" "$c_reset"
    else
        printf "  %b%s%b\n" "$c_teal" "$label" "$c_reset"
    fi
    if [[ ! -s "$log" ]]; then
        Say info "Nothing logged yet."
        Say info "$log"
        return 0
    fi
    ScheduleLogView "$log" "$want" "$action"
    Say info "$log"
}

# dc schedule logs [action [N|--all]]
ScheduleLogs() {
    if [[ $# -eq 0 ]]; then
        ScheduleLogsTable
    else
        ScheduleLogsShow "$@"
    fi
}

# ScheduleAdd <action> [options...] <m> <h> <dom> <mon> <dow>
ScheduleAdd() {
    local action="${1:-}"
    [[ $# -gt 0 ]] && shift
    local expr line answer existing=0 opt label nopts renamed
    local -a keep=() opts=() fields=()

    if [[ -z "$action" ]] || ! ScheduleAllowed "$action"; then
        Say bad "Schedule needs an allowed action."
        if renamed="$(ActionRenamed "$action")"; then
            Say info "$action is now $renamed."
        fi
        Say info "$(ActionsWithFlag j)"
        Say next "dc schedule add images --pull 0 4 '*' '*' '*'"
        exit 1
    fi
    if [[ $# -lt 5 ]]; then
        Say bad "Cron needs five fields. Quote the stars so the shell keeps them."
        Say next "dc schedule add images --pull 0 4 '*' '*' '*'"
        exit 1
    fi
    nopts=$(( $# - 5 ))
    opts=("${@:1:$nopts}")
    fields=("${@:$((nopts + 1))}")
    for opt in "${opts[@]}"; do
        if ! ActionHasOption "$action" "$opt"; then
            ActionLookup "$action"
            Say bad "$action does not take $opt."
            if [[ -n "$ACT_OPTS" ]]; then
                Say info "$action takes: $ACT_OPTS"
            else
                Say info "$action takes no options."
            fi
            exit 1
        fi
    done
    if ! ScheduleCronExprOk "${fields[@]}"; then
        Say bad "Cron needs five fields. Quote the stars so the shell keeps them."
        Say next "dc schedule add images --pull 0 4 '*' '*' '*'"
        exit 1
    fi
    expr="${fields[*]}"
    label="$action"
    [[ ${#opts[@]} -gt 0 ]] && label+=" ${opts[*]}"
    while IFS= read -r line || [[ -n "$line" ]]; do
        if ScheduleParseLine "$line" && [[ "$SCHED_ACTION" == "$action" ]]; then
            existing=1
            continue
        fi
        keep+=("$line")
    done < <(ReadCrontab)
    if [[ "$existing" -eq 1 ]]; then
        answer="$(Ask "Replace schedule for $action with $label at '$expr'? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left crontab unchanged."
            return 0
        fi
    else
        answer="$(Ask "Schedule $label at '$expr'? [y/N]")"
        if [[ "$answer" != [yY] ]]; then
            Say info "Left crontab unchanged."
            return 0
        fi
    fi
    mkdir -p "$(ScheduleLogDir)" || {
        Say bad "Could not create $(ScheduleLogDir)."
        exit 1
    }
    keep+=("$(ScheduleLine "$action" "$nopts" "${opts[@]}" "${fields[@]}")")
    if ! printf '%s\n' "${keep[@]}" | WriteCrontab; then
        Say bad "Could not update crontab."
        exit 1
    fi
    Say ok "Scheduled $label: $expr"
    Say info "log $(ScheduleLogFile "$action")"
}

ScheduleRemove() {
    local action="$1" line found=0 answer
    local -a keep=()

    if [[ ! "$action" =~ ^[a-z0-9-]+$ ]]; then
        Say bad "Remove needs a scheduled action name."
        Say next "dc schedule remove images"
        exit 1
    fi
    while IFS= read -r line; do
        if ScheduleParseLine "$line" && [[ "$SCHED_ACTION" == "$action" ]]; then
            found=1
            continue
        fi
        keep+=("$line")
    done < <(ReadCrontab)
    if [[ "$found" -eq 0 ]]; then
        Say info "No schedule for $action."
        return 0
    fi
    answer="$(Ask "Remove schedule for $action? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        Say info "Left crontab unchanged."
        return 0
    fi
    if [[ ${#keep[@]} -eq 0 ]]; then
        if ! WriteCrontab </dev/null; then
            # empty crontab: crontab -r is clearer on some systems
            crontab -r 2>/dev/null || true
        fi
    else
        if ! printf '%s\n' "${keep[@]}" | WriteCrontab; then
            Say bad "Could not update crontab."
            exit 1
        fi
    fi
    Say ok "Removed schedule for $action."
}

Schedule() {
    local sub

    sub="${EXTRA_ARGS[0]:-list}"
    # The listings are tables with no banner; the rest do work.
    [[ "$sub" == "list" || "$sub" == "logs" || "$sub" == "log" ]] || Banner "schedule"
    if ! command -v crontab >/dev/null 2>&1; then
        Say bad "crontab is required."
        exit 1
    fi
    case "$sub" in
        list|"")
            ScheduleList
            ;;
        logs|log)
            ScheduleLogs "${EXTRA_ARGS[@]:1}"
            ;;
        add)
            ScheduleAdd "${EXTRA_ARGS[@]:1}"
            ;;
        remove|rm)
            if [[ ${#EXTRA_ARGS[@]} -ne 2 ]]; then
                Say bad "Remove needs one action."
                Say next "dc schedule remove images"
                exit 1
            fi
            ScheduleRemove "${EXTRA_ARGS[1]}"
            ;;
        *)
            Say bad "Use list, logs, add, or remove."
            Say next "dc schedule"
            Say next "dc schedule logs"
            Say next "dc schedule logs images"
            Say next "dc schedule add images --pull 0 4 '*' '*' '*'"
            Say next "dc schedule remove images"
            exit 1
            ;;
    esac
}

DocsFile() {
    printf '%s\n' "$SCRIPT_WORKING_DIR/DOCS.md"
}

DocsTopics() {
    local file topic
    file="$(DocsFile)"
    [[ -f "$file" ]] || return 0
    while IFS= read -r topic; do
        [[ -n "$topic" ]] && printf '%s\n' "$topic"
    done < <(tr -d '\r' <"$file" | grep -E '^### [a-z0-9]+$' | sed 's/^### //')
}

DocsShowSection() {
    local file="$1" topic="$2"
    local line in=0 found=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" == "### $topic" ]]; then
            in=1
            found=1
            printf '%s\n' "$line"
            continue
        fi
        if [[ "$in" -eq 1 ]]; then
            if [[ "$line" =~ ^###\  || "$line" =~ ^##\  ]]; then
                break
            fi
            printf '%s\n' "$line"
        fi
    done < "$file"
    [[ "$found" -eq 1 ]]
}

DocsShowFile() {
    local file="$1"
    if command -v less >/dev/null 2>&1 && [[ -t 1 ]]; then
        less -R "$file"
        return
    fi
    if command -v more >/dev/null 2>&1 && [[ -t 1 ]]; then
        more "$file"
        return
    fi
    cat "$file"
}

Docs() {
    local file topic="${EXTRA_ARGS[0]:-}"
    if [[ -z "$topic" && -n "${folder:-}" && "$folder" != "all" ]]; then
        topic="$folder"
    fi
    if [[ ${#EXTRA_ARGS[@]} -gt 1 ]]; then
        Say bad "Docs takes an optional topic."
        Say next "dc docs"
        Say next "dc docs images"
        exit 1
    fi

    Banner "docs"
    file="$(DocsFile)"
    if [[ ! -f "$file" ]]; then
        Say bad "Documentation file not found: $file"
        Say info "Run dc update --force to download DOCS.md."
        exit 1
    fi
    if [[ -z "$topic" ]]; then
        Say info "Full reference: $file"
        Say next "dc docs images"
        DocsShowFile "$file"
        return 0
    fi
    topic="${topic,,}"
    if ! DocsShowSection "$file" "$topic"; then
        Say bad "No docs for: $topic"
        Say info "Topics:"
        DocsTopics | while IFS= read -r line; do
            printf "  %b·%b  %s\n" "$c_teal" "$c_reset" "$line"
        done
        exit 1
    fi
}

PrintBashrc() {
    local line file answer last
    line="$(BashrcSourceLine)"
    line="${line%$'\n'}"
    if [[ -z "${HOME:-}" ]]; then
        printf "  %b✘%b  HOME is not set.\n" "$c_red" "$c_reset" >&2
        printf '\n%s\n\n' "$line" >&2
        exit 1
    fi
    file="$HOME/.bashrc"
    if BashrcHasSource "$file" "$line"; then
        printf "  %b✔%b  Already in ~/.bashrc.\n" "$c_green" "$c_reset" >&2
        return 0
    fi
    printf "  %b·%b  This line is not in ~/.bashrc.\n" "$c_teal" "$c_reset" >&2
    printf '\n%s\n\n' "$line" >&2
    answer="$(Ask "Add it to ~/.bashrc? [y/N]")"
    if [[ "$answer" != [yY] ]]; then
        printf "  %b·%b  Left ~/.bashrc unchanged.\n" "$c_teal" "$c_reset" >&2
        return 0
    fi
    if [[ -e "$file" && ! -f "$file" ]]; then
        printf "  %b✘%b  ~/.bashrc is not a file.\n" "$c_red" "$c_reset" >&2
        exit 1
    fi
    if [[ -e "$file" && ! -w "$file" ]]; then
        printf "  %b✘%b  Cannot write ~/.bashrc.\n" "$c_red" "$c_reset" >&2
        exit 1
    fi
    {
        if [[ -s "$file" ]]; then
            last="$(tail -c 1 "$file" || true)"
            [[ "$last" == $'\n' ]] || printf '\n'
        fi
        printf '%s\n' "$line"
    } >>"$file" || {
        printf "  %b✘%b  Could not update ~/.bashrc.\n" "$c_red" "$c_reset" >&2
        exit 1
    }
    printf "  %b✔%b  Added the source line to ~/.bashrc.\n" "$c_green" "$c_reset" >&2
    printf "  %b·%b  Open a new shell to use dc.\n" "$c_teal" "$c_reset" >&2
}

# Do the Things
ScheduleRunStart
action_lc="${action:-}"
action_lc="${action_lc,,}"
# setup runs before .env exists on a new install. bashrc is its old name.
if [[ "$action_lc" == "setup" || "$action_lc" == "bashrc" ]]; then
    [[ "$action_lc" == "bashrc" ]] && Say warn "bashrc is now setup. The old name still works for now."
    if [[ "${folder,,}" == "bashrc" ]]; then
        EXTRA_ARGS=("bashrc" "${EXTRA_ARGS[@]}")
    fi
    Setup
    exit 0
fi
CheckEnv;
CheckEnvVariables;
if [[ "$action_lc" == "path" ]]; then
    Path
    exit 0
fi
WHERE_VAR=""
if [[ "$action_lc" == "where" ]]; then
    WHERE_VAR="${EXTRA_ARGS[0]:-}"
    if [[ -z "$WHERE_VAR" && -n "${folder:-}" && "${folder,,}" != "all" ]]; then
        WHERE_VAR="$folder"
    fi
fi
LowerCaseArguments;
if [[ "$action" == "receive" ]]; then
    Receive
    exit $?
fi
if ActionHasFlag "$action" d; then
    CheckDockerCompose
fi
CheckAction;

exit 0
