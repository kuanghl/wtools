#!/bin/bash
# ==============================================================================
# create_user.sh  —  Ubuntu user provisioning script (v3)
# Supports: Ubuntu 20.04 / 22.04 / 24.04 (Debian family, uses adduser/usermod)
#
# Key design goals (v3):
#   1. DEFAULT_GROUPS array is the single source of truth for "default groups".
#      Extending privilege/group policy later = edit one line, no flag changes.
#   2. Groups are validated with `getent group` BEFORE `usermod -aG`, so a
#      missing group (e.g. docker not installed) is a WARNING, not a failure —
#      important for cross-host reuse.
#   3. All existing groups are applied in ONE usermod call (comma-joined),
#      keeping the operation atomic-ish and minimizing churn on /etc/group.
#   4. Flags are orthogonal and mutually checked:
#        -g/--groups  overrides DEFAULT_GROUPS (comma-separated)
#        -n/--no-groups  skips group configuration entirely
#        -g + -n together => hard error (ambiguous intent, fail fast)
#   5. Password can be supplied non-interactively (-p) or via passwd prompt,
#      so the script works both in CI/cloud-init and on an interactive shell.
#   6. Idempotent-guard: refuses to run if the target user already exists.
#
# It is NON-DESTRUCTIVE w.r.t. existing users: only creates a new account and
# appends supplementary groups; no removal, no overwrite.
#
# Usage:
#   chmod +x create_user.sh
#   sudo ./create_user.sh -u alice -p 'Pass123'            # default groups
#   sudo ./create_user.sh -u bob   -p 'Pass123' -g sudo,www-data
#   sudo ./create_user.sh -u carol                         # prompt for password
#   sudo ./create_user.sh -u dave  -n                      # no groups at all
#   sudo ./create_user.sh -h                               # help
#
# Docker rootfs build context (for reference):
#   docker import ngis-aig.tar ubuntu_24.04.4:ngis_aig
#   docker run -it --name ngis_aig_build -v ~/:/workspace \
#              ubuntu_24.04.4:ngis_aig /bin/bash
#   docker exec -it ngis_aig_build /bin/bash
#   # or
#   docker load -i ubuntu_24.04.4.tar
#   docker run -it --name ngis_aig_build -v ~/:/workspace \
#              ubuntu_24.04.4:ngis_aig bash
#   docker exec -it ngis_aig_build /bin/bash
# ==============================================================================

# ==========================================
# Global Variables
# ==========================================
USERNAME=""
PASSWORD=""

# Default groups to add to the new user.
# Extend this array to add more default groups in the future,
# e.g. DEFAULT_GROUPS=("sudo" "docker" "www-data" "adm")
DEFAULT_GROUPS=("sudo" "docker")

# Custom groups from -g/--groups (comma-separated). Empty means DEFAULT_GROUPS.
CUSTOM_GROUPS=""

# Set to true via -n/--no-groups to skip all group configuration.
NO_GROUPS="false"

# ------------------------------------------
# Function: usage (Print help information)
# ------------------------------------------
usage() {
    cat << EOF
Usage: $0 [options]

Options:
  -u, --username <name>    Specify the username to create (required)
  -p, --password <pass>    Specify the user password (optional, prompts interactively if omitted)
  -g, --groups <list>      Comma-separated list of groups to add the user to.
                           Overrides the default groups (${DEFAULT_GROUPS[*]}).
  -n, --no-groups          Do not add the user to any group
  -h, --help               Display this help message

Defaults:
  If neither -g nor -n is given, the user is added to: ${DEFAULT_GROUPS[*]}
  (Only groups that actually exist on the system are added.)

Example:
  $0 -u newuser -p MyPass123
  $0 -u newuser -p MyPass123 -g sudo,docker,www-data
  $0 -u newuser -p MyPass123 -n
EOF
    exit 0
}

# ------------------------------------------
# Function: check_root
# Description: Check if the script is run with root privileges
# ------------------------------------------
check_root() {
    if [ "$EUID" -ne 0 ]; then
        echo "Error: Please run this script with sudo or as root." >&2
        exit 1
    fi
}

# ------------------------------------------
# Function: user_exists
# Description: Check if the user already exists
# ------------------------------------------
user_exists() {
    local user=$1
    if id "$user" &>/dev/null; then
        echo "Error: User $user already exists!" >&2
        exit 1
    fi
}

# ------------------------------------------
# Function: trim
# Description: Trim leading/trailing whitespace from a string
# ------------------------------------------
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ------------------------------------------
# Function: add_user_to_groups
# Description: Add user to multiple groups.
#              Usage: add_user_to_groups <user> <group1> <group2> ...
#              Each group is checked before being added.
# ------------------------------------------
add_user_to_groups() {
    local user="$1"
    shift

    local group
    local -a valid_groups=()
    local -a skipped_groups=()

    # Verify group existence first
    for group in "$@"; do
        [ -z "$group" ] && continue
        if getent group "$group" >/dev/null 2>&1; then
            valid_groups+=("$group")
        else
            skipped_groups+=("$group")
        fi
    done

    # Add all existing groups in one usermod call
    if [ ${#valid_groups[@]} -gt 0 ]; then
        local group_csv
        group_csv=$(IFS=,; echo "${valid_groups[*]}")

        if usermod -aG "$group_csv" "$user"; then
            echo ">>> User $user successfully added to groups: $group_csv"
        else
            echo "Error: Failed to add user $user to groups: $group_csv" >&2
            return 1
        fi
    fi

    # Report skipped groups
    if [ ${#skipped_groups[@]} -gt 0 ]; then
        echo ">>> Warning: Groups not found, skipped: ${skipped_groups[*]}" >&2
    fi

    return 0
}

# ------------------------------------------
# Function: create_user
# Description: Create user and set password/permissions
# ------------------------------------------
create_user() {
    local user=$1
    local pass=$2

    echo ">>> Creating user: $user ..."

    # Create user and skip interactive prompts
    if ! adduser --gecos "" --disabled-password "$user"; then
        echo "Error: Failed to create user $user!" >&2
        exit 1
    fi

    # Set password
    if [ -n "$pass" ]; then
        echo "$user:$pass" | chpasswd
        echo ">>> Password has been set."
    else
        echo ">>> Please set a password for $user:"
        passwd "$user"
    fi

    # Determine which groups to add
    local -a groups_to_add=()

    if [ "$NO_GROUPS" = "true" ]; then
        echo ">>> Group configuration skipped (-n/--no-groups)."
    elif [ -n "$CUSTOM_GROUPS" ]; then
        # Split comma-separated list and trim whitespace
        local raw_groups=()
        IFS=',' read -r -a raw_groups <<< "$CUSTOM_GROUPS"
        local g
        for g in "${raw_groups[@]}"; do
            g="$(trim "$g")"
            [ -n "$g" ] && groups_to_add+=("$g")
        done
    else
        groups_to_add=("${DEFAULT_GROUPS[@]}")
    fi

    if [ ${#groups_to_add[@]} -gt 0 ]; then
        if ! add_user_to_groups "$user" "${groups_to_add[@]}"; then
            echo ">>> Warning: Some groups could not be configured for $user." >&2
        fi
    fi

    echo ">>> User $user created successfully!"
}

# ------------------------------------------
# Function: parse_args
# Description: Parse command-line arguments
# ------------------------------------------
parse_args() {
    # Use getopt to parse long and short arguments
    local TEMP
    TEMP=$(getopt -o u:p:g:nh --long username:,password:,groups:,no-groups,help -n "$0" -- "$@")

    if [ $? != 0 ]; then
        usage
    fi

    eval set -- "$TEMP"

    while true; do
        case "$1" in
            -u | --username )
                USERNAME="$2"
                shift 2
                ;;
            -p | --password )
                PASSWORD="$2"
                shift 2
                ;;
            -g | --groups )
                CUSTOM_GROUPS="$2"
                shift 2
                ;;
            -n | --no-groups )
                NO_GROUPS="true"
                shift
                ;;
            -h | --help )
                usage
                ;;
            -- )
                shift
                break
                ;;
            * )
                echo "Internal Error: Argument parsing failed."
                exit 1
                ;;
        esac
    done

    # Validate required arguments
    if [ -z "$USERNAME" ]; then
        echo "Error: Username is required (-u/--username)." >&2
        echo "Use -h for help information."
        exit 1
    fi

    # -g and -n are mutually exclusive
    if [ "$NO_GROUPS" = "true" ] && [ -n "$CUSTOM_GROUPS" ]; then
        echo "Error: -g/--groups and -n/--no-groups cannot be used together." >&2
        exit 1
    fi
}

# ==========================================
# Main Function / Program Entry
# ==========================================
main() {
    parse_args "$@"
    check_root
    user_exists "$USERNAME"
    create_user "$USERNAME" "$PASSWORD"
}

# Execute the main function
main "$@"