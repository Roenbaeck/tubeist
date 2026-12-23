#!/bin/sh
# Uses only grep, which every macOS and CI image has. A missing tool or file
# must fail this check: an earlier version passed whenever ripgrep was absent.
set -eu

repository_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repository_root"

# grep: 0 = found, 1 = nothing found, anything else = it could not search.
search() {
    status=0
    grep "$@" || status=$?
    if [ "$status" -gt 1 ]; then
        echo "Could not search the production sources (grep exit $status)." >&2
        exit 2
    fi
    return "$status"
}

if search -rnE --include='*.swift' --exclude='CredentialStore.swift' \
    'FragmentPusher|Twitch|HLSServer|StreamDestination|EncodedStreamDelivery' Tubeist
then
    echo "Forbidden legacy streaming reference found in production sources." >&2
    exit 1
fi

# List every hard-coded host, then keep those that are not YouTube or Google.
hosts=$(search -noE 'https?://[^]/"[:space:]?#)}>,;]*' \
    Tubeist/EncodedOutputRouter.swift \
    Tubeist/Streamer.swift \
    Tubeist/YouTubeHLSUploader.swift \
    Tubeist/YouTubeService.swift) || {
    status=$?
    # Both production hosts are written out in these files. Finding none means
    # that they moved and this list no longer covers them.
    [ "$status" -ne 1 ] || echo "No production hosts found; update the files this check covers." >&2
    exit "$status"
}
if printf '%s\n' "$hosts" | \
    search -vE '://([A-Za-z0-9-]+\.)*(youtube\.com|googleapis\.com|google\.com)(:[0-9]+)?$'
then
    echo "Hard-coded non-YouTube production upload host found." >&2
    exit 1
fi

echo "YouTube-only production-source check passed."
