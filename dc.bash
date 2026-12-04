# Sourced from ~/.bashrc. See README.md.
COMPOSE_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_SH="$COMPOSE_HOME/compose.sh"

# Prints "name|flags|options" for each visible action in the compose.sh ActionSpec.
_dc_actions() {
    awk -F'|' '
        /^# @actions$/ {p=1; next}
        /^# @end$/ {exit}
        p && !/^#/ && NF > 1 && $2 !~ /h/ {print $1 "|" $2 "|" $5}
    ' "$COMPOSE_SH"
}

# Prints the options column for action $1.
_dc_action_opts() {
    local name flags opts
    while IFS='|' read -r name flags opts; do
        if [[ "$name" == "$1" ]]; then
            printf '%s' "$opts"
            return
        fi
    done < <(_dc_actions)
}

# Prints action names whose flags contain $1.
_dc_actions_flag() {
    local name flags out=""
    while IFS='|' read -r name flags _; do
        [[ "$flags" == *"$1"* ]] && out+="$name "
    done < <(_dc_actions)
    printf '%s' "${out% }"
}

dc() {
    local action="${1:-}"
    shift || true
    local service="" flags
    local -a extra=()
    flags="$(awk -F'|' -v a="$action" '
        /^# @actions$/ {p=1; next}
        /^# @end$/ {exit}
        p && $1 == a {print $2; exit}
    ' "$COMPOSE_SH")"
    if [[ "$flags" == *s* && $# -gt 0 && "$1" != -* ]]; then
        service="$1"
        shift
    fi
    extra=("$@")
    if [[ -n "$service" ]]; then
        "$COMPOSE_SH" -a "$action" -s "$service" -- "${extra[@]}"
    elif [[ ${#extra[@]} -gt 0 ]]; then
        "$COMPOSE_SH" -a "$action" -- "${extra[@]}"
    else
        "$COMPOSE_SH" -a "$action"
    fi
}

# Prints the last value of key $1 in the project .env: quotes removed, and a
# trailing " # comment" on an unquoted value dropped (same rules as compose.sh).
_dc_env_value() {
    local env_file="$COMPOSE_HOME/.env"
    local line value
    [[ -f "$env_file" ]] || return 0
    line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" "$env_file" | tail -n 1)"
    value="${line#*=}"
    value="${value#"${value%%[![:space:]]*}"}"
    case "$value" in
        \"*\"*) value="${value:1}"; value="${value%%\"*}" ;;
        \'*\'*) value="${value:1}"; value="${value%%\'*}" ;;
        *)
            [[ "$value" =~ [[:space:]]# ]] && value="${value%%"${BASH_REMATCH[0]}"*}"
            value="${value%"${value##*[![:space:]]}"}"
            ;;
    esac
    printf '%s' "$value"
}

_dc_apps_dir() {
    local value
    value="$(_dc_env_value APPS)"
    if [[ -n "$value" && -d "$value" ]]; then
        printf '%s' "$value"
        return
    fi
    printf '%s' "$COMPOSE_HOME"
}

_dc_archive_dir() {
    local apps value
    apps="$(_dc_apps_dir)"
    value="$(_dc_env_value ARCHIVE)"
    value="${value//\$\{APPS\}/$apps}"
    value="${value//\$APPS/$apps}"
    if [[ -n "$value" ]]; then
        printf '%s' "$value"
        return
    fi
    printf '%s' "$apps/.archive"
}

_dc_compose_hosts() {
    local file="$HOME/.ssh/compose-hosts" short user
    local opts=""

    [[ -f "$file" ]] || return 0
    while read -r short user; do
        [[ -n "$short" ]] || continue
        opts+=" $short"
    done < "$file"
    printf '%s' "${opts# }"
}

# Prints the app keys under services: in service $1's compose file
# (enabled file first, else the disabled one).
_dc_service_apps() {
    local dir file name
    dir="$(_dc_apps_dir)/$1"
    for name in "$(_dc_env_value COMPOSE_FILE)" "$(_dc_env_value COMPOSE_FILE_DISABLED)"; do
        if [[ -n "$name" && -f "$dir/$name" ]]; then
            file="$dir/$name"
            break
        fi
    done
    [[ -n "$file" ]] || return 0
    awk '
        { sub(/\r$/, "") }
        /^services[ \t]*:/ { s = 1; next }
        !s || /^[ \t]*(#.*)?$/ { next }
        /^[^ ]/ { exit }
        {
            match($0, /^ */)
            if (!i) i = RLENGTH
            if (RLENGTH != i) next
            k = substr($0, i + 1)
            if (k ~ /^-/) next
            sub(/[ \t]*:.*$/, "", k)
            gsub(/["\047]/, "", k)
            print k
        }
    ' "$file"
}

_dc_completions() {
    local cur opts_a opts_s opts_arch opts_hosts apps archive dir name flags opts
    local a_name a_flags a_opts
    cur="${COMP_WORDS[COMP_CWORD]}"

    opts_a=""
    flags=""
    opts=""
    while IFS='|' read -r a_name a_flags a_opts; do
        opts_a+="$a_name "
        if [[ "$a_name" == "${COMP_WORDS[1]:-}" ]]; then
            flags="$a_flags"
            opts="$a_opts"
        fi
    done < <(_dc_actions)
    opts_a="${opts_a% }"
    apps="$(_dc_apps_dir)"
    opts_s="all"
    for dir in "$apps"/*/; do
        [[ -d "$dir" ]] || continue
        name="$(basename "$dir")"
        opts_s+=" $name"
    done
    archive="$(_dc_archive_dir)"
    opts_arch="all"
    for dir in "$archive"/*/; do
        [[ -d "$dir" ]] || continue
        name="$(basename "$dir")"
        opts_arch+=" $name"
    done

    if [[ "$COMP_CWORD" -eq 1 ]]; then
        COMPREPLY=( $(compgen -W "$opts_a" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 2 && "${COMP_WORDS[1]}" == "docs" ]]; then
        COMPREPLY=( $(compgen -W "$opts_a" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 2 && "$cur" == -* && -n "$opts" ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 2 && "${COMP_WORDS[1]}" == "unarchive" ]]; then
        COMPREPLY=( $(compgen -W "$opts_arch" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 2 && ( "${COMP_WORDS[1]}" == "move" || "${COMP_WORDS[1]}" == "rename" ) ]]; then
        COMPREPLY=( $(compgen -W "$opts_s ${opts_arch#all }" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 2 && "$flags" == *s* ]]; then
        COMPREPLY=( $(compgen -W "$opts_s" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 2 && -n "$opts" ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 3 && ( "${COMP_WORDS[1]}" == "enable" || "${COMP_WORDS[1]}" == "disable" ) ]]; then
        COMPREPLY=( $(compgen -W "$(_dc_service_apps "${COMP_WORDS[2]}")" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 3 && "${COMP_WORDS[1]}" == "move" ]]; then
        opts_hosts="$(_dc_compose_hosts)"
        COMPREPLY=( $(compgen -W "$opts_hosts" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 3 && "${COMP_WORDS[1]}" == "schedule" && ( "${COMP_WORDS[2]}" == "add" || "${COMP_WORDS[2]}" == "remove" || "${COMP_WORDS[2]}" == "logs" ) ]]; then
        COMPREPLY=( $(compgen -W "$(_dc_actions_flag j)" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 4 && "${COMP_WORDS[1]}" == "schedule" && "${COMP_WORDS[2]}" == "logs" ]]; then
        COMPREPLY=( $(compgen -W "--all" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 3 && "$flags" == *s* && -n "$opts" ]]; then
        COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
    elif [[ "$COMP_CWORD" -eq 4 && "${COMP_WORDS[1]}" == "schedule" && "${COMP_WORDS[2]}" == "add" ]]; then
        COMPREPLY=( $(compgen -W "$(_dc_action_opts "${COMP_WORDS[3]}")" -- "$cur") )
    fi
}

complete -F _dc_completions dc
