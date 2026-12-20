#!/usr/bin/env bash
# fluxer-bot-stats.sh - keep your Fluxer bot's server count in sync with bot lists.
#
# Drop this file anywhere (for example inside your bot's folder), run it once,
# and it asks for your credentials, checks them, posts the count, and sets up a
# recurring job so the number stays right.
#
# Needs: bash, curl, and one of jq / python3 / node (to read JSON).
# Licence: MIT.

set -u

VERSION="1.0.0"
FLUXER_INSTANCE="${FLUXER_INSTANCE:-https://fluxer.com}"
INTERVAL_MINUTES=30
MARKER="# fluxer-bot-stats"
USER_AGENT="fluxer-bot-stats/$VERSION"

# Where this file lives, so it works from any directory.
if command -v readlink >/dev/null 2>&1 && readlink -f "$0" >/dev/null 2>&1; then
    SCRIPT_PATH="$(readlink -f "$0")"
else
    SCRIPT_PATH="$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd)/$(basename -- "$0")"
fi
SCRIPT_DIR="$(dirname -- "$SCRIPT_PATH")"
CONFIG_FILE="$SCRIPT_DIR/.fluxer-bot-stats.env"
LOG_FILE="$SCRIPT_DIR/.fluxer-bot-stats.log"

BOT_TOKEN=""
BOT_ID=""
FLUXERLIST_KEY=""
FBL_TOKEN=""

WORKDIR=""
cleanup() { [ -n "$WORKDIR" ] && rm -rf "$WORKDIR"; }
trap cleanup EXIT

# ---------------------------------------------------------------- output ---

info() { printf '%s\n' "$*"; }
ok()   { printf '  ok    %s\n' "$*"; }
warn() { printf '  warn  %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 2; }

usage() {
    cat <<'USAGE'
fluxer-bot-stats.sh - post your Fluxer bot's server count to bot lists.

  ./fluxer-bot-stats.sh              set up, check the credentials, post once,
                                     and install the recurring job
  ./fluxer-bot-stats.sh --test       post once now and show the full result
  ./fluxer-bot-stats.sh --dry-run    show what would be posted, send nothing
  ./fluxer-bot-stats.sh run          the job itself (quiet, for cron)
  ./fluxer-bot-stats.sh status       what is configured and when it last ran
  ./fluxer-bot-stats.sh uninstall    remove the job and the saved credentials

Config lives next to this script in .fluxer-bot-stats.env, mode 600.
USAGE
}

have() { command -v "$1" >/dev/null 2>&1; }

need_curl() { have curl || die "curl is required (apt install curl / apk add curl)."; }

# One of these reads JSON for us; all three are common on a small server.
json_tool() {
    if have jq; then printf 'jq'
    elif have python3; then printf 'python3'
    elif have node; then printf 'node'
    fi
}

require_json_tool() {
    JSON_TOOL="$(json_tool)"
    [ -n "$JSON_TOOL" ] || die "one of jq, python3 or node is needed to read JSON (apt install jq)."
}

json_length() {
    case "$JSON_TOOL" in
        jq)      jq 'length' "$1" 2>/dev/null ;;
        python3) python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$1" 2>/dev/null ;;
        node)    node -e 'const fs=require("fs");process.stdout.write(String(JSON.parse(fs.readFileSync(process.argv[1],"utf8")).length))' "$1" 2>/dev/null ;;
    esac
}

json_last_id() {
    case "$JSON_TOOL" in
        jq)      jq -r '.[-1].id // empty' "$1" 2>/dev/null ;;
        python3) python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d[-1].get("id",""))' "$1" 2>/dev/null ;;
        node)    node -e 'const fs=require("fs");const d=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));process.stdout.write(String(d[d.length-1].id||""))' "$1" 2>/dev/null ;;
    esac
}

shell_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

prompt_secret() {
    local prompt="$1" value=""
    if [ -t 0 ]; then
        printf '%s' "$prompt" >&2
        IFS= read -r -s value || true
        printf '\n' >&2
    else
        IFS= read -r value || true
    fi
    printf '%s' "$value"
}

# ----------------------------------------------------------------- config ---

read_config() {
    [ -f "$CONFIG_FILE" ] || return 1
    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|\#*) continue ;; esac
        key="${line%%=*}"
        value="${line#*=}"
        value="${value%\"}"; value="${value#\"}"
        case "$key" in
            FLUXER_BOT_TOKEN) BOT_TOKEN="$value" ;;
            BOT_ID) BOT_ID="$value" ;;
            FLUXERLIST_KEY) FLUXERLIST_KEY="$value" ;;
            FBL_TOKEN) FBL_TOKEN="$value" ;;
        esac
    done < "$CONFIG_FILE"
    return 0
}

write_config() {
    local tmp="$CONFIG_FILE.tmp.$$"
    umask 077
    {
        printf '# fluxer-bot-stats credentials. Keep this file private (mode 600).\n'
        printf '# Never commit it. The tool adds it to .gitignore when this folder is a git repo.\n'
        printf 'FLUXER_BOT_TOKEN=%s\n' "$BOT_TOKEN"
        printf 'BOT_ID=%s\n' "$BOT_ID"
        printf 'FLUXERLIST_KEY=%s\n' "$FLUXERLIST_KEY"
        printf 'FBL_TOKEN=%s\n' "$FBL_TOKEN"
    } > "$tmp" || die "Could not write $tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$CONFIG_FILE" || die "Could not write $CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"
}

derive_bot_id() {
    local token="$1" head
    head="${token%%.*}"
    case "$head" in
        ''|*[!0-9]*) printf '' ;;
        *) printf '%s' "$head" ;;
    esac
}

keep_out_of_git() {
    local target="$1"
    git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1 || return 0
    git -C "$SCRIPT_DIR" check-ignore -q "$target" 2>/dev/null && return 0
    {
        printf '\n# added by fluxer-bot-stats.sh - credentials and log must never be committed\n'
        printf '%s\n' "$target"
    } >> "$SCRIPT_DIR/.gitignore"
    info "  added $target to .gitignore in $SCRIPT_DIR"
}

# ------------------------------------------------------------------- http ---

HTTP_STATUS="000"
HTTP_ERROR=""
BODY_FILE=""

# Secrets go in a private curl config file instead of the command line, so they
# never show up in `ps`.
http_request() {
    local method="$1" url="$2" auth="${3:-}" body="${4:-}"
    local conf="$WORKDIR/curl.conf" err="$WORKDIR/curl.err"
    BODY_FILE="$WORKDIR/body.out"
    : > "$BODY_FILE"
    : > "$err"
    {
        printf 'silent\n'
        printf 'max-time = 25\n'
        printf 'user-agent = "%s"\n' "$USER_AGENT"
        [ -n "$auth" ] && printf 'header = "Authorization: %s"\n' "$auth"
    } > "$conf"
    chmod 600 "$conf"
    if [ -n "$body" ]; then
        HTTP_STATUS="$(curl -K "$conf" -X "$method" -H 'Content-Type: application/json' \
            --data "$body" -o "$BODY_FILE" -w '%{http_code}' "$url" 2>"$err")" || true
    else
        HTTP_STATUS="$(curl -K "$conf" -X "$method" -o "$BODY_FILE" \
            -w '%{http_code}' "$url" 2>"$err")" || true
    fi
    HTTP_STATUS="${HTTP_STATUS:-000}"
    HTTP_ERROR="$(head -c 300 "$err" 2>/dev/null | tr '\n' ' ')"
}

body_snippet() {
    head -c 300 "$BODY_FILE" 2>/dev/null | tr '\n\r\t' '   '
}

# ----------------------------------------------------------------- fluxer ---

API_BASE=""

resolve_api_base() {
    local base
    if [ -n "${FLUXER_API_BASE:-}" ]; then
        API_BASE="${FLUXER_API_BASE%/}"
        return 0
    fi
    http_request GET "$FLUXER_INSTANCE/.well-known/fluxer"
    if [ "$HTTP_STATUS" = "200" ]; then
        base="$(grep -o '"api_public"[[:space:]]*:[[:space:]]*"[^"]*"' "$BODY_FILE" 2>/dev/null \
            | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
        if [ -n "$base" ]; then
            API_BASE="${base%/}"
            return 0
        fi
    fi
    API_BASE="$FLUXER_INSTANCE/api"
    warn "could not read $FLUXER_INSTANCE/.well-known/fluxer; assuming $API_BASE"
}

guild_count() {
    local after="" total=0 len last page=0 url
    while [ "$page" -lt 500 ]; do
        page=$((page + 1))
        url="$API_BASE/v1/users/@me/guilds?limit=200"
        [ -n "$after" ] && url="$url&after=$after"
        http_request GET "$url" "Bot $BOT_TOKEN"
        case "$HTTP_STATUS" in
            200) ;;
            401) die "Fluxer rejected the bot token (401). Copy it again from User Settings > Developer > Applications and run this script again." ;;
            403) die "Fluxer refused the guild list (403). That does not look like a bot token." ;;
            429) die "Fluxer is rate limiting the guild list (429). Try again in a minute." ;;
            000) die "Could not reach $API_BASE ($HTTP_ERROR)." ;;
            *)   die "Fluxer returned $HTTP_STATUS for the guild list: $(body_snippet)" ;;
        esac
        len="$(json_length "$BODY_FILE")"
        [ -n "$len" ] || die "Could not read the guild list. Install jq, python3 or node."
        total=$((total + len))
        if [ "$len" -lt 200 ]; then
            printf '%s' "$total"
            return 0
        fi
        last="$(json_last_id "$BODY_FILE")"
        [ -n "$last" ] || die "Fluxer's guild list had no id to continue from."
        after="$last"
    done
    die "Gave up after 500 pages of guilds."
}

# ---------------------------------------------------------------- the sites ---
# Each bot list is one slug here plus its arms in the four site_* functions.
# Adding another list means adding its slug and those arms; nothing else changes.

SITE_SLUGS="fluxerlist fbl"

site_label() {
    case "$1" in
        fluxerlist) printf 'FluxerList' ;;
        fbl)        printf 'FBL' ;;
    esac
}

site_field() {
    case "$1" in
        fluxerlist) printf 'FLUXERLIST_KEY' ;;
        fbl)        printf 'FBL_TOKEN' ;;
    esac
}

site_base() {
    case "$1" in
        fluxerlist) printf '%s' "${FLUXERLIST_BASE:-https://fluxerlist.com}" ;;
        fbl)        printf '%s' "${FBL_BASE:-https://fbl.gg}" ;;
    esac
}

site_key() {
    case "$1" in
        fluxerlist) printf '%s' "$FLUXERLIST_KEY" ;;
        fbl)        printf '%s' "$FBL_TOKEN" ;;
    esac
}

site_auth() {
    case "$1" in
        fluxerlist) printf 'Bearer %s' "$FLUXERLIST_KEY" ;;
        fbl)        printf '%s' "$FBL_TOKEN" ;;
    esac
}

site_verify() {
    case "$1" in
        fluxerlist) http_request GET "$(site_base fluxerlist)/api/v1/bots/$BOT_ID" "$(site_auth fluxerlist)" ;;
        fbl)        http_request GET "$(site_base fbl)/api/v1/bots/$BOT_ID/votes" "$(site_auth fbl)" ;;
    esac
}

site_post() {
    local slug="$1" count="$2"
    case "$slug" in
        fluxerlist) http_request POST "$(site_base fluxerlist)/api/v1/bots/$BOT_ID/stats" "$(site_auth fluxerlist)" "{\"serverCount\": $count}" ;;
        fbl)        http_request POST "$(site_base fbl)/api/v1/bots/$BOT_ID/stats" "$(site_auth fbl)" "{\"server_count\": $count}" ;;
    esac
}

site_hint() {
    local slug="$1" status="$2"
    case "$slug:$status" in
        fluxerlist:400) printf 'serverCount must be a whole number, and no more than 10 times the previous count once the bot is above 100 servers.' ;;
        fluxerlist:401) printf 'the FluxerList key was rejected. Keys start with fl_; generate a new one under Developer > API.' ;;
        fluxerlist:403) printf 'this key does not belong to the bot owner or to a listed developer.' ;;
        fluxerlist:404) printf 'no FluxerList listing matches bot id %s.' "$BOT_ID" ;;
        fluxerlist:429) printf 'over the 12 posts an hour or the monthly limit. Not retrying; the next scheduled run will post.' ;;
        fbl:401)        printf 'the FBL token was rejected. Generate a new one on the bot edit page, API tab.' ;;
        fbl:403)        printf 'this token does not belong to that listing.' ;;
        fbl:404)        printf 'no FBL listing matches bot id %s.' "$BOT_ID" ;;
        fbl:429)        printf 'FBL rate limit hit, and a 429 blocks the token for one hour. Not retrying.' ;;
        *:5??)          printf 'the site had a server error. Not retrying; the next scheduled run will post.' ;;
        *)              printf '' ;;
    esac
}

# ---------------------------------------------------------------- posting ---

verify_site() {
    local slug="$1" label hint
    label="$(site_label "$slug")"
    site_verify "$slug"
    case "$HTTP_STATUS" in
        200|201)
            ok "$label: the credential works. $(body_snippet)"
            return 0
            ;;
        401)
            hint="$(site_hint "$slug" 401)"
            warn "$label: $hint"
            return 1
            ;;
        403)
            hint="$(site_hint "$slug" 403)"
            warn "$label: $hint"
            return 1
            ;;
        404)
            hint="$(site_hint "$slug" 404)"
            warn "$label: the credential was accepted, but $hint Add the bot to that list, or fix the bot id."
            return 1
            ;;
        000)
            warn "$label: could not reach $(site_base "$slug") ($HTTP_ERROR)."
            return 1
            ;;
        *)
            hint="$(site_hint "$slug" "$HTTP_STATUS")"
            warn "$label: unexpected answer ($HTTP_STATUS). $hint $(body_snippet)"
            return 1
            ;;
    esac
}

post_site() {
    local slug="$1" count="$2" verbose="$3" label hint
    label="$(site_label "$slug")"
    site_post "$slug" "$count"
    case "$HTTP_STATUS" in
        200|201|204)
            [ "$verbose" = "1" ] && info "  ok    $label: posted ($HTTP_STATUS) $(body_snippet)"
            return 0
            ;;
        000)
            warn "$label: could not reach $(site_base "$slug") ($HTTP_ERROR). The next run will try again."
            return 1
            ;;
        *)
            hint="$(site_hint "$slug" "$HTTP_STATUS")"
            warn "$label: failed ($HTTP_STATUS). $hint"
            [ -n "$(body_snippet)" ] && warn "$label: the site said: $(body_snippet)"
            return 1
            ;;
    esac
}

post_everything() {
    # $1 = 1 for verbose, 0 for the quiet cron line. Sets POST_FAILED and prints the summary.
    local verbose="$1" count summary="" slug state rc=0 configured=0
    count="$(guild_count)" || exit 2
    summary="count=$count"
    for slug in $SITE_SLUGS; do
        if [ -z "$(site_key "$slug")" ]; then
            summary="$summary $slug=skipped"
            continue
        fi
        configured=$((configured + 1))
        if post_site "$slug" "$count" "$verbose"; then
            state="ok"
        else
            state="failed"
            rc=1
        fi
        summary="$summary $slug=$state"
    done
    if [ "$configured" -eq 0 ]; then
        die "No bot-list keys are set. Run $(basename "$SCRIPT_PATH") with no arguments to add one."
    fi
    info "$summary"
    return "$rc"
}

cmd_run() {
    read_config || die "Not set up yet. Run $(basename "$SCRIPT_PATH") with no arguments first."
    require_json_tool
    need_curl
    resolve_api_base
    post_everything 0
}

cmd_test() {
    read_config || die "Not set up yet. Run $(basename "$SCRIPT_PATH") with no arguments first."
    require_json_tool
    need_curl
    resolve_api_base
    info "Reading the server count from $API_BASE ..."
    post_everything 1
}

cmd_dry() {
    read_config || die "Not set up yet. Run $(basename "$SCRIPT_PATH") with no arguments first."
    require_json_tool
    need_curl
    resolve_api_base
    local count slug label auth
    count="$(guild_count)" || exit 2
    info "Bot $BOT_ID is in $count server(s)."
    info ""
    info "Dry run: nothing is sent, and no key is shown."
    info ""
    for slug in $SITE_SLUGS; do
        label="$(site_label "$slug")"
        if [ -z "$(site_key "$slug")" ]; then
            info "$label: skipped, $(site_field "$slug") is not set"
            continue
        fi
        case "$slug" in
            fluxerlist)
                info "Would POST $(site_base "$slug")/api/v1/bots/$BOT_ID/stats"
                info "  Authorization: Bearer <hidden>"
                info "  {\"serverCount\": $count}"
                ;;
            fbl)
                info "Would POST $(site_base "$slug")/api/v1/bots/$BOT_ID/stats"
                info "  Authorization: <hidden>"
                info "  {\"server_count\": $count}"
                ;;
        esac
    done
}

# -------------------------------------------------------------- the setup ---

cmd_setup() {
    need_curl
    require_json_tool
    local token fluxerlist fbl count answer

    info "fluxer-bot-stats $VERSION"
    info ""
    info "Credentials are saved to $CONFIG_FILE (mode 600) and never printed back."
    if [ -f "$CONFIG_FILE" ]; then
        read_config
        info "A config already exists here; press Enter to keep any value you do not want to change."
    fi
    info ""

    token="$(prompt_secret "Fluxer bot token (hidden, blank to keep the current one): ")"
    [ -z "$token" ] && token="$BOT_TOKEN"
    [ -n "$token" ] || die "A bot token is needed: that is how the real server count is read."
    case "$token" in
        *.*) ;;
        *) warn "that does not look like a Fluxer bot token (<application id>.<secret>)." ;;
    esac
    BOT_TOKEN="$token"
    local derived
    derived="$(derive_bot_id "$token")"
    if [ -n "$derived" ]; then
        BOT_ID="$derived"
    elif [ -z "$BOT_ID" ]; then
        die "Could not read the bot id from the token. It should look like <application id>.<secret>."
    fi
    info ""
    info "Checking the bot token with Fluxer ..."
    resolve_api_base
    http_request GET "$API_BASE/v1/users/@me" "Bot $BOT_TOKEN"
    case "$HTTP_STATUS" in
        200) ok "Fluxer: the token works. $(body_snippet)" ;;
        401) die "Fluxer rejected the bot token (401). Copy it again from User Settings > Developer > Applications." ;;
        000) die "Could not reach $API_BASE ($HTTP_ERROR)." ;;
        *)   warn "Fluxer answered $HTTP_STATUS: $(body_snippet)" ;;
    esac
    count="$(guild_count)" || exit 2
    ok "Fluxer: bot $BOT_ID is in $count server(s)."

    info ""
    fluxerlist="$(prompt_secret "FluxerList API key (starts with fl_, hidden, blank to skip): ")"
    [ -z "$fluxerlist" ] && fluxerlist="$FLUXERLIST_KEY"
    FLUXERLIST_KEY="$fluxerlist"
    if [ -n "$FLUXERLIST_KEY" ]; then
        case "$FLUXERLIST_KEY" in
            fl_*) ;;
            *) warn "FluxerList keys start with fl_; saving it as typed." ;;
        esac
        info "Checking the FluxerList key ..."
        verify_site fluxerlist || warn "FluxerList will still be tried when the count is posted."
    else
        info "  FluxerList: skipped, no key given."
    fi

    info ""
    fbl="$(prompt_secret "FBL API token (hidden, blank to skip): ")"
    [ -z "$fbl" ] && fbl="$FBL_TOKEN"
    FBL_TOKEN="$fbl"
    if [ -n "$FBL_TOKEN" ]; then
        info "Checking the FBL token ..."
        verify_site fbl || warn "FBL will still be tried when the count is posted."
    else
        info "  FBL: skipped, no token given."
    fi

    write_config
    info ""
    info "Saved to $CONFIG_FILE (mode 600)."
    keep_out_of_git "$(basename "$CONFIG_FILE")"
    keep_out_of_git "$(basename "$LOG_FILE")"

    info ""
    info "Posting the count once now ..."
    post_everything 1 || warn "at least one site failed above; the schedule is still installed so the next run can succeed."

    info ""
    info "Setting up the recurring job ..."
    install_schedule

    info ""
    info "Done. Check it any time with: $(basename "$SCRIPT_PATH") status"
}

# ------------------------------------------------------------- scheduling ---

cron_line() {
    printf '*/%s * * * * %s run >> %s 2>&1 %s' \
        "$INTERVAL_MINUTES" "$(shell_quote "$SCRIPT_PATH")" "$(shell_quote "$LOG_FILE")" "$MARKER"
}

install_schedule() {
    local tmp unit_dir
    if have crontab; then
        tmp="$WORKDIR/crontab.new"
        ( crontab -l 2>/dev/null || true ) | grep -v 'fluxer-bot-stats' > "$tmp" || true
        cron_line >> "$tmp"
        if crontab "$tmp" 2>/dev/null; then
            info "  cron: one entry in your crontab, every $INTERVAL_MINUTES minutes"
            info "  log:  $LOG_FILE"
            return 0
        fi
        warn "could not write your crontab, trying a systemd user timer instead."
    fi
    if have systemctl && systemctl --user show-environment >/dev/null 2>&1; then
        unit_dir="$HOME/.config/systemd/user"
        mkdir -p "$unit_dir"
        cat > "$unit_dir/fluxer-bot-stats.service" <<UNIT
[Unit]
Description=Post the Fluxer bot server count to bot lists

[Service]
Type=oneshot
ExecStart="$SCRIPT_PATH" run
StandardOutput=append:$LOG_FILE
StandardError=append:$LOG_FILE
UNIT
        cat > "$unit_dir/fluxer-bot-stats.timer" <<UNIT
[Unit]
Description=Run fluxer-bot-stats every $INTERVAL_MINUTES minutes

[Timer]
OnCalendar=*:0/$INTERVAL_MINUTES
Persistent=true

[Install]
WantedBy=timers.target
UNIT
        if systemctl --user daemon-reload >/dev/null 2>&1 \
            && systemctl --user enable --now fluxer-bot-stats.timer >/dev/null 2>&1; then
            info "  systemd user timer: every $INTERVAL_MINUTES minutes"
            info "  log: $LOG_FILE"
            info "  run this once as root so the timer keeps going while you are logged out:"
            info "    loginctl enable-linger ${USER:-your-user}"
            return 0
        fi
        warn "systemd refused the timer."
    fi
    die "No crontab and no systemd user session here. Add this line to your crontab yourself:
$(cron_line)"
}

remove_schedule() {
    local tmp
    if have crontab; then
        if crontab -l 2>/dev/null | grep -q 'fluxer-bot-stats'; then
            tmp="$WORKDIR/crontab.old"
            ( crontab -l 2>/dev/null || true ) | grep -v 'fluxer-bot-stats' > "$tmp" || true
            crontab "$tmp" 2>/dev/null || warn "could not rewrite the crontab."
        fi
    fi
    if [ -f "$HOME/.config/systemd/user/fluxer-bot-stats.timer" ]; then
        systemctl --user disable --now fluxer-bot-stats.timer >/dev/null 2>&1 || true
        rm -f "$HOME/.config/systemd/user/fluxer-bot-stats.service" \
              "$HOME/.config/systemd/user/fluxer-bot-stats.timer"
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
    return 0
}

schedule_line() {
    local found=""
    if have crontab; then
        found="$(crontab -l 2>/dev/null | grep 'fluxer-bot-stats' || true)"
    fi
    if [ -n "$found" ]; then
        printf 'cron: %s' "$found"
    elif [ -f "$HOME/.config/systemd/user/fluxer-bot-stats.timer" ]; then
        printf 'systemd user timer: %s' "$HOME/.config/systemd/user/fluxer-bot-stats.timer"
    else
        printf 'not installed'
    fi
}

# --------------------------------------------------------------- commands ---

cmd_status() {
    if [ -f "$CONFIG_FILE" ]; then
        read_config
        info "Config:   $CONFIG_FILE ($(ls -l "$CONFIG_FILE" | cut -c1-10))"
    else
        info "Config:   not created yet ($CONFIG_FILE)"
    fi
    info "Bot token: $([ -n "$BOT_TOKEN" ] && echo set || echo missing)"
    info "Bot id:    ${BOT_ID:-unknown}"
    info "FluxerList: $([ -n "$FLUXERLIST_KEY" ] && echo set || echo not set)"
    info "FBL:        $([ -n "$FBL_TOKEN" ] && echo set || echo not set)"
    info "Schedule:  $(schedule_line)"
    info "Log:       $LOG_FILE"
    if [ -f "$LOG_FILE" ]; then
        info "Last runs:"
        tail -n 3 "$LOG_FILE" | sed 's/^/  /'
    fi
}

cmd_uninstall() {
    local answer=""
    if [ "${1:-}" != "-y" ] && [ "${1:-}" != "--yes" ]; then
        if [ -t 0 ]; then
            printf 'Remove the scheduled job and delete %s? [y/N] ' "$CONFIG_FILE" >&2
            IFS= read -r answer || true
            case "$answer" in
                y|Y|yes|YES) ;;
                *) info "Nothing was removed."; return 0 ;;
            esac
        else
            die "Refusing to remove anything without --yes."
        fi
    fi
    remove_schedule
    info "Removed the scheduled job."
    if [ -f "$CONFIG_FILE" ]; then
        rm -f "$CONFIG_FILE" && info "Deleted $CONFIG_FILE"
    else
        info "No saved config at $CONFIG_FILE."
    fi
    [ -f "$LOG_FILE" ] && rm -f "$LOG_FILE" && info "Deleted $LOG_FILE"
    info "The script itself is still at $SCRIPT_PATH; delete it with rm when you are done."
}

# ------------------------------------------------------------------- main ---

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/fluxer-bot-stats.XXXXXX")" || die "Could not create a temporary directory."
chmod 700 "$WORKDIR"

case "${1:-}" in
    "")                 cmd_setup ;;
    setup)              cmd_setup ;;
    run|post)           cmd_run ;;
    --test|test)        cmd_test ;;
    --dry-run|dry-run)  cmd_dry ;;
    status)             cmd_status ;;
    uninstall)          shift; cmd_uninstall "${1:-}" ;;
    -h|--help|help)     usage ;;
    --version|version)  info "fluxer-bot-stats $VERSION" ;;
    *)                  usage; exit 2 ;;
esac
