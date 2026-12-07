#!/usr/bin/env bash
# Enforces the module boundaries in CLAUDE.md ("Rules") that the compiler cannot.
# Package dependency direction itself is enforced by the Package.swift manifests.
set -uo pipefail
cd "$(dirname "$0")/.."

status=0
fail() { echo "boundary violation: $1"; echo "$2" | sed 's/^/    /'; status=1; }

# check DESCRIPTION REGEX PATH... : fails if REGEX matches in any Swift file under PATH...
check() {
  local description="$1" regex="$2"; shift 2
  local hits
  # Comment lines don't count: mentioning plex.tv in a doc comment is not Plex knowledge.
  hits=$(grep -rnE --include='*.swift' "$regex" "$@" 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)
  [[ -n "$hits" ]] && fail "$description" "$hits"
}

OUTSIDE_PLEXKIT=(Packages/MediaCore/Sources Packages/LibraryStore/Sources Packages/PlaybackPlanner/Sources Packages/PlaybackKit/Sources Packages/AppCore/Sources Packages/DesignSystem/Sources Packages/AppUI/Sources Apps)
OUTSIDE_PLAYBACKKIT=(Packages/MediaCore/Sources Packages/PlaybackPlanner/Sources Packages/PlexKit/Sources Packages/LibraryStore/Sources Packages/AppCore/Sources Packages/DesignSystem/Sources Packages/AppUI/Sources Apps)

# Rule 1: only PlexKit knows about Plex URLs and headers.
check "Plex headers/hosts outside PlexKit" 'X-Plex-|plex\.tv|plex\.direct|/library/(sections|metadata|parts)' "${OUTSIDE_PLEXKIT[@]}"

# Backends are adapters: only AppCore's composition root picks one. Everything else uses MediaCore,
# so adding a backend (e.g. JellyfinKit) touches only that backend's package and Composition/.
hits=$(grep -rnE --include='*.swift' '^\s*(@testable\s+)?import\s+PlexKit\b' Packages/MediaCore Packages/LibraryStore Packages/PlaybackKit Packages/DesignSystem Packages/AppUI Packages/AppCore/Sources Apps 2>/dev/null \
  | grep -v '^Packages/AppCore/Sources/AppCore/Composition/' || true)
[[ -n "$hits" ]] && fail "a backend imported outside AppCore/Composition" "$hits"

# MediaCore is backend-neutral: no backend's name in its code (comments may give examples).
check "backend-specific code in MediaCore" '[Pp]lex|[Jj]ellyfin' Packages/MediaCore/Sources

# Rule 2: player engines stay behind PlayerAdapter.
check "player engine imported outside PlaybackKit" '^\s*(@preconcurrency\s+)?import\s+(Libmpv|MPVKit)\b' "${OUTSIDE_PLAYBACKKIT[@]}"
# AVKit outside PlaybackKit only for the TV's display manager (`UIWindow.avDisplayManager`, Match
# Content), in a Platform/ file; never its player UI.
hits=$(grep -rnE --include='*.swift' '^\s*(@preconcurrency\s+)?import\s+AVKit\b' "${OUTSIDE_PLAYBACKKIT[@]}" 2>/dev/null | grep -v '/Platform/' || true)
[[ -n "$hits" ]] && fail "AVKit imported outside PlaybackKit and Platform/" "$hits"

# The playback planner is a pure function of value types: Foundation and MediaCore only, so every
# decision is testable without a device (docs/playback-architecture.md).
hits=$(grep -rnE --include='*.swift' '^\s*(@preconcurrency\s+|@_exported\s+|@testable\s+)?import\s+' Packages/PlaybackPlanner/Sources 2>/dev/null \
  | grep -vE 'import\s+(Foundation|MediaCore)\s*$' || true)
[[ -n "$hits" ]] && fail "PlaybackPlanner imports something other than Foundation/MediaCore" "$hits"

# Storage stays in LibraryStore.
check "GRDB imported outside LibraryStore" '^\s*import\s+GRDB\b' Packages/PlexKit/Sources Packages/PlaybackKit/Sources Packages/AppCore/Sources Packages/DesignSystem/Sources Packages/AppUI/Sources Apps

# Rule 3: shared packages are platform-neutral. AppKit/UIKit only in files under a `Platform/`
# directory, and those files must guard the import with #if os(...)/canImport(...).
hits=$(grep -rlE --include='*.swift' '^\s*import\s+(AppKit|UIKit)\b' Packages/*/Sources 2>/dev/null | grep -v '/Platform/' || true)
[[ -n "$hits" ]] && fail "AppKit/UIKit imported in a shared package outside a Platform/ directory" "$hits"
for file in $(grep -rlE --include='*.swift' '^\s*import\s+(AppKit|UIKit)\b' Packages/*/Sources 2>/dev/null | grep '/Platform/' || true); do
  grep -qE '^\s*#if\s+(os\(|canImport\()' "$file" || fail "unguarded AppKit/UIKit import" "$file"
done

# Rule 4: every colour comes from DesignSystem's Palette, so there is one place to adjust them. Screens and
# components name Palette colours; only Palette.swift spells out values.
hits=$(grep -rnE --include='*.swift' 'Color\((hex:|red:|white:|\.sRGB)|Color\.(orange|red|yellow|green|blue|purple|pink|gray)\b|[(,][[:space:]]*\.(orange|red|yellow|green|blue|purple|pink|gray)[[:space:]]*[),]' \
  Packages/DesignSystem/Sources Packages/AppUI/Sources Apps 2>/dev/null \
  | grep -v 'DesignSystem/Theme/Palette.swift' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)
[[ -n "$hits" ]] && fail "a colour outside Palette.swift" "$hits"

# The native engine's clock: only PlaybackClock drives the renderers' synchronizer, so every rate
# and position change goes through PlaybackCore (the transport's one place of decision). The
# launch warm-up only connects to the media server, and never plays.
hits=$(grep -rnE --include='*.swift' 'AVSampleBufferRenderSynchronizer' Packages/*/Sources Apps 2>/dev/null \
  | grep -vE 'PlaybackKit/Native/(Core/PlaybackClock|PlaybackWarmUp).swift' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)
[[ -n "$hits" ]] && fail "the render synchronizer used outside PlaybackClock" "$hits"

# Rule 6: no tokens committed in fixtures.
hits=$(grep -rnE 'X-Plex-Token=[A-Za-z0-9_-]{8,}|"(authToken|accessToken)"\s*:\s*"[A-Za-z0-9_-]{8,}"' Fixtures/plex 2>/dev/null | grep -v 'REDACTED' || true)
[[ -n "$hits" ]] && fail "unscrubbed Plex token in fixtures" "$hits"

[[ $status -eq 0 ]] && echo "boundaries OK"
exit $status
