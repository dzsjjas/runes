#!/usr/bin/env bash

VERSION=1.1
RED="\033[31m"
GREEN="\033[1;32m"
YELLOW="\033[1;33m"
RESET="\033[0m"
INFO="[${GREEN}INFO${RESET}]"
WARN="[${YELLOW}WARN${RESET}]"
ERROR="[${RED}ERROR${RESET}]"

[ "$EUID" != 0 ] && SUDO=sudo

USAGE() {
    cat <<EOF

SSH Key Installer $VERSION

Usage:
  bash ssh_key.sh [options...] <arg>

Options:
  -o        Overwrite mode (replace existing keys entirely)
  -g <id>   Get public key from GitHub by GitHub username
  -u <url>  Get public key from a URL
  -f <path> Get public key from a local file
  -p <port> Change SSH port
  -d        Disable password login (only if authorized_keys is non-empty)

Examples:
  bash ssh_key_installer.sh -g torvalds
  bash ssh_key_installer.sh -o -f ~/.ssh/id_ed25519.pub
  bash ssh_key_installer.sh -p 2222 -d -g torvalds

EOF
}

# ---------- helpers ----------

die() {
    echo -e "${ERROR} $*" >&2
    exit 1
}

# Validate that a string looks like one or more SSH public keys
validate_pubkey() {
    local key="$1"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        [[ "$line" =~ ^# ]] && continue
        if ! echo "$line" | grep -qE \
            '^(ssh-(rsa|dss|ed25519|ecdsa)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)'; then
            die "Content does not look like a valid SSH public key:\n  $line"
        fi
    done <<<"$key"
}

# ---------- key sources ----------

get_github_key() {
    if [ -z "$KEY_ID" ]; then
        read -r -e -p "Please enter the GitHub account: " KEY_ID
        [ -z "$KEY_ID" ] && die "Invalid input."
    fi
    echo -e "${INFO} Fetching key(s) for GitHub user: ${KEY_ID}"

    # Use GitHub API to get keys with id and type info
    local api_resp
    api_resp=$(curl -fsSL "https://api.github.com/users/${KEY_ID}/keys") \
        || die "Failed to reach GitHub API."

    # Check for API error (e.g. user not found returns {"message":"Not Found",...})
    if echo "$api_resp" | grep -q '"message"'; then
        local msg; msg=$(echo "$api_resp" | grep -o '"message":"[^"]*"' | cut -d'"' -f4)
        die "GitHub API error: ${msg}"
    fi

    # Parse ids and keys using only bash + grep/sed (no jq dependency)
    local ids=() keys=()
    local entry id key
    while IFS= read -r entry; do
        id=$(echo "$entry"  | grep -o '"id":[0-9]*'       | grep -o '[0-9]*')
        key=$(echo "$entry" | grep -o '"key":"[^"]*"'     | sed 's/"key":"//;s/"$//')
        [ -n "$id" ] && [ -n "$key" ] && ids+=("$id") && keys+=("$key")
    done < <(echo "$api_resp" | tr '}' '\n')

    [ "${#keys[@]}" -eq 0 ] && die "No SSH keys found for GitHub account: ${KEY_ID}"

    # If only one key, use it directly without prompting
    if [ "${#keys[@]}" -eq 1 ]; then
        echo -e "${INFO} Found 1 key, using it automatically."
        echo -e "  [1] ID: ${ids[0]}  ${keys[0]:0:40}..."
        PUB_KEY="${keys[0]}"
        validate_pubkey "$PUB_KEY"
        return
    fi

    # Multiple keys: display list and let user choose
    echo -e "${INFO} Found ${#keys[@]} keys for user ${KEY_ID}:\n"
    local i
    for i in "${!keys[@]}"; do
        local keytype keycomment
        keytype=$(echo "${keys[$i]}"   | awk '{print $1}')
        keycomment=$(echo "${keys[$i]}" | awk '{print $NF}')
        printf "  [%d] ID: %-12s  Type: %-20s  Comment: %s\n" \
            $((i+1)) "${ids[$i]}" "$keytype" "$keycomment"
    done
    echo -e "  [a] Install all keys\n"

    local choice
    while true; do
        read -r -p "Select key to install [1-${#keys[@]}/a]: " choice
        if [ "$choice" = "a" ]; then
            PUB_KEY=$(printf "%s\n" "${keys[@]}")
            break
        elif [[ "$choice" =~ ^[0-9]+$ ]] && \
             [ "$choice" -ge 1 ] && [ "$choice" -le "${#keys[@]}" ]; then
            PUB_KEY="${keys[$((choice-1))]}"
            echo -e "${INFO} Selected key ID: ${ids[$((choice-1))]}"
            break
        else
            echo -e "${WARN} Invalid choice, please enter a number between 1 and ${#keys[@]}, or 'a'."
        fi
    done

    validate_pubkey "$PUB_KEY"
}

get_url_key() {
    if [ -z "$KEY_URL" ]; then
        read -r -e -p "Please enter the URL: " KEY_URL
        [ -z "$KEY_URL" ] && die "Invalid input."
    fi
    echo -e "${INFO} Fetching key from URL: ${KEY_URL}"
    PUB_KEY=$(curl -fsSL "$KEY_URL") \
        || die "Failed to fetch key from URL."
    [ -z "$PUB_KEY" ] && die "No content received from URL."
    validate_pubkey "$PUB_KEY"
}

get_local_key() {
    if [ -z "$KEY_PATH" ]; then
        read -r -e -p "Please enter the file path: " KEY_PATH
        [ -z "$KEY_PATH" ] && die "Invalid input."
    fi
    [ -f "$KEY_PATH" ] || die "File not found: ${KEY_PATH}"
    echo -e "${INFO} Reading key from: ${KEY_PATH}"
    PUB_KEY=$(cat "$KEY_PATH") || die "Failed to read file."
    [ -z "$PUB_KEY" ]  && die "File is empty."
    validate_pubkey "$PUB_KEY"
}

# ---------- install ----------

install_key() {
    [ -z "$PUB_KEY" ] && die "No SSH key to install."

    local auth_file="${HOME}/.ssh/authorized_keys"

    if [ ! -f "$auth_file" ]; then
        echo -e "${INFO} Creating ${auth_file} ..."
        mkdir -p "${HOME}/.ssh"
        touch "$auth_file" || die "Failed to create ${auth_file}."
    fi

    if [ "$OVERWRITE" = "1" ]; then
        echo -e "${INFO} Overwriting authorized_keys ..."
        printf "%s\n" "$PUB_KEY" > "$auth_file" \
            || die "Failed to write authorized_keys."
    else
        local added=0
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            [[ "$line" =~ ^# ]] && continue
            if grep -qF "$line" "$auth_file" 2>/dev/null; then
                echo -e "${WARN} Key already present, skipping: ${line:0:40}..."
            else
                printf "%s\n" "$line" >> "$auth_file" \
                    || die "Failed to append to authorized_keys."
                added=$((added + 1))
            fi
        done <<<"$PUB_KEY"
        [ "$added" -eq 0 ] && echo -e "${WARN} All keys were already installed." && return
    fi

    chmod 700 "${HOME}/.ssh"
    chmod 600 "$auth_file"

    if grep -qF "$(echo "$PUB_KEY" | head -1)" "$auth_file"; then
        echo -e "${INFO} SSH key(s) installed successfully!"
    else
        die "SSH key installation could not be verified!"
    fi
}

# ---------- sshd config ----------

sshd_config_path() {
    if [ "$(uname -o 2>/dev/null)" = "Android" ]; then
        echo "$PREFIX/etc/ssh/sshd_config"
    else
        echo "/etc/ssh/sshd_config"
    fi
}

set_sshd_option() {
    local directive="$1" value="$2"
    local cfg; cfg=$(sshd_config_path)

    if grep -qE "^#?[[:space:]]*${directive}[[:space:]]" "$cfg" 2>/dev/null; then
        $SUDO sed -i -E "s|^#?[[:space:]]*(${directive})[[:space:]].*|\1 ${value}|" "$cfg"
    else
        echo "${directive} ${value}" | $SUDO tee -a "$cfg" >/dev/null
    fi
}

change_port() {
    [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && [ "$SSH_PORT" -ge 1 ] && [ "$SSH_PORT" -le 65535 ] \
        || die "Invalid port number: ${SSH_PORT}"
    echo -e "${INFO} Changing SSH port to ${SSH_PORT} ..."
    set_sshd_option "Port" "$SSH_PORT" \
        && echo -e "${INFO} SSH port changed successfully." \
        || die "Failed to change SSH port."
    RESTART_SSHD="1"
}

disable_password() {
    local auth_file="${HOME}/.ssh/authorized_keys"

    if [ ! -s "$auth_file" ]; then
        die "authorized_keys is missing or empty. Install an SSH key first to avoid being locked out."
    fi

    echo -e "${WARN} About to disable password login. Make sure your SSH key works before proceeding."
    read -r -p "Type 'yes' to confirm: " CONFIRM
    [ "$CONFIRM" = "yes" ] || { echo -e "${INFO} Aborted."; exit 0; }

    echo -e "${INFO} Disabling password login ..."
    set_sshd_option "PasswordAuthentication" "no"  || die "Failed to set PasswordAuthentication."
    set_sshd_option "PubkeyAuthentication"   "yes" || die "Failed to set PubkeyAuthentication."
    echo -e "${INFO} Password login disabled."
    RESTART_SSHD="1"
}

# ---------- restart sshd ----------

restart_sshd() {
    if [ "$(uname -o 2>/dev/null)" = "Android" ]; then
        echo -e "${INFO} Please restart sshd or the Termux app for changes to take effect."
        return
    fi
    echo -e "${INFO} Restarting sshd ..."
    if $SUDO systemctl restart sshd 2>/dev/null || $SUDO service ssh restart 2>/dev/null; then
        echo -e "${INFO} sshd restarted successfully."
    else
        echo -e "${WARN} Could not restart sshd automatically. Please restart it manually."
    fi
}

# ---------- main ----------

if [ $# -eq 0 ]; then
    USAGE
    exit 1
fi

OVERWRITE="0"
RESTART_SSHD="0"
DO_DISABLE_PASSWORD="0"
NEW_PORT=""
FETCH_MODE=""
FETCH_ARG=""

while getopts ":og:u:f:p:d" OPT; do
    case $OPT in
        o) OVERWRITE="1" ;;
        g) FETCH_MODE="github"; FETCH_ARG="$OPTARG" ;;
        u) FETCH_MODE="url";    FETCH_ARG="$OPTARG" ;;
        f) FETCH_MODE="local";  FETCH_ARG="$OPTARG" ;;
        p) NEW_PORT="$OPTARG" ;;
        d) DO_DISABLE_PASSWORD="1" ;;
        :) echo -e "${ERROR} Option -${OPTARG} requires an argument."; USAGE; exit 1 ;;
        ?) echo -e "${ERROR} Unknown option: -${OPTARG}";              USAGE; exit 1 ;;
    esac
done

if [ -n "$FETCH_MODE" ]; then
    case "$FETCH_MODE" in
        github) KEY_ID="$FETCH_ARG";   get_github_key ;;
        url)    KEY_URL="$FETCH_ARG";  get_url_key ;;
        local)  KEY_PATH="$FETCH_ARG"; get_local_key ;;
    esac
    install_key
fi

if [ -n "$NEW_PORT" ]; then
    SSH_PORT="$NEW_PORT"
    change_port
fi

if [ "$DO_DISABLE_PASSWORD" = "1" ]; then
    disable_password
fi

[ "$RESTART_SSHD" = "1" ] && restart_sshd

exit 0
