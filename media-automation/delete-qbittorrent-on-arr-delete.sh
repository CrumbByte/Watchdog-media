#!/usr/bin/env bash
set -Eeuo pipefail

LOG_FILE=/config/logs/delete-qbittorrent-on-arr-delete.log
SECRETS_FILE=/run/secrets/media-stack
STATE_DIR=/config/scripts/delete-qbittorrent-state
PENDING_DIR=/config/scripts/delete-qbittorrent-pending
QBIT_URL=http://torrent.saulix.com:8080

log() {
    printf '%s %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*" >>"$LOG_FILE"
}
valid_hash() {
    [[ ${1:-} =~ ^[0-9A-Fa-f]{40}$|^[0-9A-Fa-f]{64}$ ]]
}
remember_hash() {
    local item_id=$1 item_title=$2 hash=${3^^} state_file tmp
    valid_hash "$hash" || {
        log "ERROR app=$app event=$event item_id=$item_id title='$item_title': invalid download ID"
        return 1
    }
    mkdir -p "$STATE_DIR"
    state_file="$STATE_DIR/$item_id.hashes"
    tmp=$(mktemp "$STATE_DIR/.${item_id}.XXXXXX")
    { [[ -f $state_file ]] && cat "$state_file"; printf '%s\n' "$hash"; } | sort -u >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$state_file"
    log "CACHED app=$app hash=$hash item_id=$item_id title='$item_title' event=$event"
}

case ${radarr_eventtype:+radarr}:${sonarr_eventtype:+sonarr} in
    radarr:) app=radarr; event=${radarr_eventtype:-}; item_id=${radarr_movie_id:-}; item_title=${radarr_movie_title:-unknown}; download_id=${radarr_download_id:-}; port=7878; delete_event=MovieDelete ;;
    :sonarr) app=sonarr; event=${sonarr_eventtype:-}; item_id=${sonarr_series_id:-}; item_title=${sonarr_series_title:-unknown}; download_id=${sonarr_download_id:-}; port=8989; delete_event=SeriesDelete ;;
    *) log "ERROR unable to identify Arr application/event"; exit 1 ;;
esac

if [[ $event == Test ]]; then
    log "TEST app=$app connection succeeded"
    exit 0
fi
if [[ ! $item_id =~ ^[0-9]+$ ]]; then
    log "ERROR app=$app event=$event title='$item_title': missing valid item ID"
    exit 1
fi
if [[ $event == Grab || $event == Download ]]; then
    [[ -n $download_id ]] || {
        log "SKIP app=$app event=$event item_id=$item_id title='$item_title': no download ID"
        exit 0
    }
    remember_hash "$item_id" "$item_title" "$download_id"
    exit 0
fi
[[ $event == "$delete_event" ]] || exit 0

[[ -r $SECRETS_FILE ]] || { log "ERROR app=$app: qBittorrent secrets are not readable"; exit 1; }
# shellcheck disable=SC1090
source "$SECRETS_FILE"
: "${QBITTORRENT_USERNAME:?missing QBITTORRENT_USERNAME}"
: "${QBITTORRENT_PASSWORD:?missing QBITTORRENT_PASSWORD}"

arr_api_key=$(sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' /config/config.xml | head -n1)
[[ -n $arr_api_key ]] || { log "ERROR app=$app: unable to read API key"; exit 1; }

cookie=$(mktemp /tmp/arr-qbit-cookie.XXXXXX)
candidates=$(mktemp /tmp/arr-qbit-candidates.XXXXXX)
trap 'rm -f "$cookie" "$candidates"' EXIT
status=$(curl --silent --show-error -o /dev/null -w '%{http_code}' \
    -c "$cookie" -H 'Host: torrent.saulix.com' \
    --data-urlencode "username=$QBITTORRENT_USERNAME" \
    --data-urlencode "password=$QBITTORRENT_PASSWORD" \
    "$QBIT_URL/api/v2/auth/login")
[[ $status == 204 ]] || { log "ERROR app=$app: qBittorrent login returned HTTP $status"; exit 1; }

state_file="$STATE_DIR/$item_id.hashes"
[[ -r $state_file ]] && cat "$state_file" >>"$candidates"

# Some Arr versions retain history after deletion; use it only as a fallback.
history_endpoint="history/movie?movieId=$item_id"
[[ $app == sonarr ]] && history_endpoint="history?page=1&pageSize=1000&seriesId=$item_id"
if history=$(curl --fail --silent --show-error -H "X-Api-Key: $arr_api_key" \
    "http://127.0.0.1:$port/api/v3/$history_endpoint"); then
    jq -r 'if type == "array" then .[] else .records[] end | .downloadId // empty' <<<"$history" >>"$candidates" || true
else
    log "WARN app=$app item_id=$item_id title='$item_title': history lookup failed; using cached hashes"
fi

# Manual Sonarr torrents are deliberately tagged with their series ID because
# they may never appear in Sonarr history or generate Grab/Download events.
if [[ $app == sonarr ]]; then
    curl --fail --silent --show-error -b "$cookie" -H 'Host: torrent.saulix.com' \
        "$QBIT_URL/api/v2/torrents/info" |
        jq -r --arg tag "series-id-$item_id" '.[] | select(((.tags // "") | split(",") | map(gsub("^\\s+|\\s+$"; "")) | index($tag)) != null) | .hash' \
        >>"$candidates"
fi

mapfile -t hashes < <(tr '[:lower:]' '[:upper:]' <"$candidates" | grep -E '^[0-9A-F]{40}$|^[0-9A-F]{64}$' | sort -u || true)
if (( ${#hashes[@]} == 0 )); then
    log "SKIP app=$app item_id=$item_id title='$item_title': no torrent hash found"
    exit 0
fi

removed=0
failed=0
for hash in "${hashes[@]}"; do
    torrent=$(curl --fail --silent --show-error -b "$cookie" -H 'Host: torrent.saulix.com' \
        "$QBIT_URL/api/v2/torrents/info?hashes=$hash") || { failed=1; continue; }
    [[ $(jq 'length' <<<"$torrent") -gt 0 ]] || continue

    category=$(jq -r '.[0].category // ""' <<<"$torrent")
    name=$(jq -r '.[0].name // "unknown"' <<<"$torrent")
    save_path=$(jq -r '.[0].save_path // "" | sub("/$"; "")' <<<"$torrent")
    content_path=$(jq -r '.[0].content_path // ""' <<<"$torrent")
    tags=$(jq -r '.[0].tags // ""' <<<"$torrent")

    if [[ $category != "$app" ]]; then
        log "REFUSE app=$app hash=$hash title='$item_title': category '$category' does not match"
        failed=1
        continue
    fi
    case "$save_path" in
        /downloads/incomplete|/downloads/incomplete/*|/downloads/complete/$app|/downloads/complete/$app/*|/downloads/approved/$app|/downloads/approved/$app/*)
            case "$content_path" in /downloads/incomplete/*|/downloads/complete/$app/*|/downloads/approved/$app/*) ;; *) failed=1; log "REFUSE app=$app hash=$hash: unexpected content path '$content_path'"; continue ;; esac
            ;;
        /downloads/seeding/${hash,,})
            case ",${tags// /}," in *,library-hardlink,*) ;; *) failed=1; log "REFUSE app=$app hash=$hash: seeding torrent lacks library-hardlink tag"; continue ;; esac
            case "$content_path" in "$save_path"/*) ;; *) failed=1; log "REFUSE app=$app hash=$hash: unexpected seeding content path '$content_path'"; continue ;; esac
            ;;
        *)
            failed=1
            log "REFUSE app=$app hash=$hash title='$item_title': unexpected save path '$save_path'"
            continue
            ;;
    esac

    if [[ ${ARR_DELETE_QBIT_DRY_RUN:-0} == 1 ]]; then
        log "DRY-RUN app=$app would remove hash=$hash torrent='$name' item_id=$item_id title='$item_title'"
        continue
    fi
    if [[ $save_path == /downloads/seeding/${hash,,} ]]; then
        # qBittorrent intentionally sees the seeding bind mount read-only. Leave
        # a durable request for the host worker to unlink the exact hash directory
        # after it confirms that the torrent job is gone.
        mkdir -p "$PENDING_DIR"
        printf '%s\t%s\t%s\n' "$app" "$item_id" "$item_title" >"$PENDING_DIR/${hash,,}.pending"
        chmod 600 "$PENDING_DIR/${hash,,}.pending"
    fi
    if curl --fail --silent --show-error -b "$cookie" -H 'Host: torrent.saulix.com' \
        --data-urlencode "hashes=$hash" --data-urlencode 'deleteFiles=true' \
        "$QBIT_URL/api/v2/torrents/delete"; then
        if [[ $save_path == /downloads/seeding/${hash,,} ]]; then
            log "REMOVED app=$app hash=$hash torrent='$name'; host payload cleanup queued item_id=$item_id title='$item_title'"
        else
            log "REMOVED app=$app hash=$hash torrent='$name' and payload item_id=$item_id title='$item_title'"
        fi
        removed=$((removed + 1))
    else
        failed=1
        log "ERROR app=$app hash=$hash torrent='$name': qBittorrent delete failed"
    fi
done

if [[ ${ARR_DELETE_QBIT_DRY_RUN:-0} != 1 && $failed == 0 ]]; then
    rm -f "$state_file"
fi
log "DONE app=$app item_id=$item_id title='$item_title' removed=$removed failed=$failed"
(( failed == 0 ))
