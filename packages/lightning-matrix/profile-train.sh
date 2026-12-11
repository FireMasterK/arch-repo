#!/usr/bin/env bash
# Training workload for lightning-matrix, run by scripts/profile.sh while the
# installed build is instrumented. PROFILE_STAGE is pgo or bolt; PROFILE_ROOT
# is the DESTDIR tree (PGO) or the package root (BOLT).
set -uo pipefail
# shellcheck source=../../scripts/profile.sh
source "${PROFILE_LIB:?PROFILE_LIB is required}"

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=${PROFILE_ROOT:?PROFILE_ROOT is required}
bin=$root/usr/bin/lightning-matrix
work=$PROFILE_DATA/train
hs_dir=$work/homeserver
mkdir -p "$work"

export PATH="$root/usr/bin:$PATH"
export LD_LIBRARY_PATH="$root/usr/lib:$root/usr/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export XDG_DATA_DIRS="$root/usr/share:/usr/share"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PROFILE_DATA/cache}"
export QT_PLUGIN_PATH="$root/usr/lib/qt6/plugins:/usr/lib/qt6/plugins"
export QML2_IMPORT_PATH="$root/usr/lib/qt6/qml:/usr/lib/qt6/qml"
# Keep the training log readable; the workload is about executing code, not
# about collecting diagnostics.
export QT_LOGGING_RULES="${QT_LOGGING_RULES:-*.debug=false}"

# --- self-checks that need no account ------------------------------------
# Argument parsing, build metadata and the backend selection paths.
profile_run_cmd "$bin" --version
profile_run_cmd "$bin" --build-info
# Probes the GStreamer call media engines exactly like a normal launch, without
# a GUI or network; exits non-zero when an element is missing, which is fine for
# a best-effort workload.
profile_run_cmd "$bin" --call-media-status
# Loads every Qt image plugin the package ships: the avatar, attachment and
# thumbnail decoders.
profile_run_cmd "$bin" --image-format-status
# The platform spell checker (a runtime dlopen) and the bundled dictionaries.
profile_run_cmd "$bin" --spell-status
# Builds and tears down every call-sound player and the noise-suppression
# graph, which is the same pipeline a call uses.
profile_run_cmd "$bin" --call-sounds-status
# Runs every publish queue through a starved consumer; the slowest of the
# workloads that need no account, at about half a minute.
if [[ ${PROFILE_DEEP:-true} == true ]]; then
  PROFILE_CMD_SECONDS=$((PROFILE_CMD_SECONDS + 60)) profile_run_cmd \
    "$bin" --call-queue-selftest
fi
# The account-scoped store cleanup path, which walks the per-account data tree.
profile_run_cmd "$bin" --reset-crypto-store

# --- homeserver ----------------------------------------------------------
# Login, initial sync, the room list, timelines with media and sending are all
# client code, but they only run against a server. A throwaway Synapse is
# started in a private directory and seeded with rooms, messages and avatars, so
# the workload exercises those paths instead of the login form alone.
hs_env=$work/homeserver.env
hs_ready=false
: >"$hs_env"
if command -v synapse_homeserver >/dev/null && command -v python3 >/dev/null; then
  profile_log 'starting a throwaway homeserver'
  if python3 "$here/profile-homeserver.py" --dir "$hs_dir" \
    --messages "${PROFILE_MATRIX_MESSAGES:-40}" >"$hs_env" 2>>"$PROFILE_DATA/logs/homeserver.log"; then
    # shellcheck disable=SC1090,SC1091
    source "$hs_env"
    hs_ready=true
    profile_log "homeserver ready at $PROFILE_MATRIX_HOMESERVER"
  else
    profile_warn 'could not start the training homeserver (see homeserver.log)'
  fi
else
  profile_warn 'matrix-synapse is not installed; the workload will not cover sync, timelines or sending'
fi

if [[ $hs_ready == true ]]; then
  # The headless Rust SDK harness: login, initial sync, room/space discovery,
  # timeline ingest, and probe sends. It drives the same backend the GUI uses and
  # reports counts instead of a window, so it covers the SDK's own code without
  # any synthetic input.
  export LIGHTNING_TEST_HOMESERVER=$PROFILE_MATRIX_HOMESERVER
  export LIGHTNING_TEST_USER=$PROFILE_MATRIX_USER_ID
  export LIGHTNING_TEST_PASSWORD=$PROFILE_MATRIX_PASSWORD
  export LIGHTNING_TEST_SEND=1
  export LIGHTNING_TEST_ROOM_ID=$PROFILE_MATRIX_ROOM_ID
  # A plain send is confirmed by the smoke harness itself (send=ok when the SDK
  # reports the event id and not_seen is not asserted here), so no expect text
  # is set: waiting for the client's own echo would only spend the timeout,
  # because the echo arrives with the same sync that confirms the send.
  unset LIGHTNING_TEST_EXPECT_TEXT
  # A fresh temporary store: first login, device creation, crypto store build.
  profile_run_cmd "$bin" --backend=rust --rust-sdk-smoke-test
  # A persistent store: the restore path, which reloads the session, the device
  # id and the crypto state instead of logging in again.
  export LIGHTNING_TEST_PERSISTENT_STORE=1
  profile_run_cmd "$bin" --backend=rust --rust-sdk-smoke-test
  profile_run_cmd "$bin" --backend=rust --rust-sdk-smoke-test
  unset LIGHTNING_TEST_PERSISTENT_STORE
  # The encrypted probe: Olm session setup, one-time key claims, Megolm key
  # sharing and encrypting the send, in the seeded encrypted room, with the
  # client's own decrypted echo as the expected text.
  if [[ -n ${PROFILE_MATRIX_SECURE_ROOM_ID:-} ]]; then
    export LIGHTNING_TEST_SEND_ENCRYPTED=1
    export LIGHTNING_TEST_ROOM_ID=$PROFILE_MATRIX_SECURE_ROOM_ID
    export LIGHTNING_TEST_EXPECT_TEXT='Lightning encrypted-send probe'
    export LIGHTNING_TEST_EXPECT_WAIT_SECONDS=${PROFILE_ENCRYPTED_WAIT_SECONDS:-60}
    profile_run_cmd "$bin" --backend=rust --rust-sdk-smoke-test
    unset LIGHTNING_TEST_SEND_ENCRYPTED
  else
    profile_warn 'the seeded homeserver has no encrypted room; the workload will not cover E2EE sends'
  fi
fi

# --- Wayland session -----------------------------------------------------
# Weston runs the Qt Wayland platform plugin, which the X11 session below
# cannot reach. It takes no synthetic input, so it only covers the window, the
# QML scene graph and the login screen's first paint.
if [[ ${PROFILE_GUI:-false} == true && ${PROFILE_WAYLAND:-true} == true ]]; then
  profile_gui_session "$bin" --backend=rust
fi

# --- interactive session -------------------------------------------------
# Everything below types into the real window: sign in, open conversations,
# scroll their histories, page back through the server's timeline, search, and
# send a message. The send is verified on the homeserver afterwards, so a
# session whose input never arrived is reported rather than assumed.

marker="lightning-profile-$(date +%s)"
encrypted_marker="lightning-secure-$marker"
logged_in=false

# wait_for_login
# The client records the account in its own settings file as soon as the login
# completes, so the file is the local, authoritative signal that it worked; a
# window that never signed in keeps the file account-free. The server's device
# list is the fallback, because a login that finishes after the file write
# (device creation is part of the same request) shows up there too.
wait_for_login() {
  local deadline=$((SECONDS + ${1:-90})) count baseline
  baseline=$(python3 "$here/profile-homeserver.py" --dir "$hs_dir" \
    --device-count 2>/dev/null || echo 0)
  while ((SECONDS < deadline)); do
    if ! kill -0 "$_PROFILE_UI_PID" 2>/dev/null; then
      return 1
    fi
    if grep -q '^\[accounts\]' "$HOME/.config/MatrixClient/matrix-client.conf" \
      2>/dev/null; then
      return 0
    fi
    count=$(python3 "$here/profile-homeserver.py" --dir "$hs_dir" \
      --device-count 2>/dev/null || echo 0)
    if [[ $count =~ ^[0-9]+$ && $baseline =~ ^[0-9]+$ ]] \
      && ((count > baseline)); then
      return 0
    fi
    sleep 2
  done
  return 1
}

# prefill_homeserver
# The client keeps the last homeserver it was pointed at in its own settings
# file, and a cold profile has none, so the login screen would open on the
# public matrix.org and offer its browser sign-in. Writing the throwaway server
# into that file first makes the client probe it on startup, which lands on the
# plain username/password form.
#
# The same file silences the software-rendering notice. Without a GPU the app
# anchors that notice over the bottom of the window, exactly where the message
# box is, so every click meant for the composer would hit the notice instead.
# The setting is versioned: the client hides the notice when the stored version
# matches its own.
prefill_homeserver() {
  local conf=$HOME/.config/MatrixClient/matrix-client.conf version
  version=$("$bin" --build-info 2>/dev/null |
    awk '$1 == "version:" { print $2; exit }')
  mkdir -p "$(dirname "$conf")"
  {
    printf '[homeserver]\nurl=%s\n' "$PROFILE_MATRIX_HOMESERVER"
    [[ -n $version ]] &&
      printf '[ui]\nsoftwareRendererNoticeDismissedVersion=%s\n' "$version"
  } >"$conf"
}

# sign_in [variant]
# The server arrives prefilled as a summary row, so the account fields are
# already on screen. Clicking a field is what gives it Qt's active focus — the
# login screen does not assign one at startup, and keys typed into a Quick
# window with no active focus item are dropped — so each field is clicked
# before it is typed into. Nothing here depends on the window size: the
# coordinates are fractions of the window. The fallback variant goes through
# the server row and lets the screen move focus into the account field itself,
# which also covers that path when the first attempt lands before the layout
# has settled.
sign_in() {
  local variant=${1:-1} w h x y user_y pass_y
  eval "$(xdotool getwindowfocus getwindowgeometry --shell)"
  w=$WIDTH
  h=$HEIGHT
  x=$((X + w / 2))
  if [[ $variant == 2 ]]; then
    profile_ui_click $((X + w * 64 / 100)) $((Y + h * 34 / 100))
    profile_ui_pause 2
    profile_ui_keys Return
    profile_ui_pause 4
    profile_ui_keys ctrl+a BackSpace
    profile_ui_type "$PROFILE_MATRIX_USER_ID"
    profile_ui_pause
    profile_ui_keys Tab ctrl+a BackSpace
    profile_ui_type "$PROFILE_MATRIX_PASSWORD"
    profile_ui_pause
    profile_ui_shot signin-filled
    profile_ui_keys Return
    return 0
  fi
  # The account fields float their labels inside the frame, so the username
  # field starts well above its caption and the password field sits just below.
  user_y=$((Y + h * 47 / 100))
  pass_y=$((Y + h * 56 / 100))
  profile_ui_click "$x" "$user_y"
  profile_ui_pause
  profile_ui_keys ctrl+a BackSpace
  profile_ui_type "$PROFILE_MATRIX_USER_ID"
  profile_ui_pause
  profile_ui_click "$x" "$pass_y"
  profile_ui_pause
  profile_ui_keys ctrl+a BackSpace
  profile_ui_type "$PROFILE_MATRIX_PASSWORD"
  profile_ui_pause
  profile_ui_shot signin-filled
  profile_ui_keys Return
}

# click_window <x-percent> <y-percent>
# Clicks a point expressed as a fraction of the focused window. Percentage
# coordinates keep working when the window is a different size than the one the
# workload was written on.
click_window() {
  local fx=$1 fy=$2 x y
  eval "$(xdotool getwindowfocus getwindowgeometry --shell)"
  x=$((X + WIDTH * fx / 100))
  y=$((Y + HEIGHT * fy / 100))
  profile_ui_click "$x" "$y"
}

# dismiss_render_notice
# Without a GPU the client starts with a notice that software rendering will be
# slow. It is anchored over the bottom of the window, where the message box is,
# so every click or keystroke meant for the composer lands on the notice
# instead. "Not now" sits on its right-hand side.
dismiss_render_notice() {
  click_window 89 83
  profile_ui_pause 2
}

# type_message <text> <strategy>
# Puts the caret in the message box and types. Two ways in, because neither is
# reliable on its own: the focus shortcut covers a message box the click misses
# (a banner or a composer toolbar can sit over the bottom strip), and the click
# covers a window where the shortcut is not delivered because Qt gave the Quick
# scene no active focus item.
type_message() {
  local text=$1 strategy=${2:-click}
  case $strategy in
  shortcut)
    profile_ui_keys ctrl+l
    profile_ui_pause
    ;;
  low)
    click_window 50 93
    profile_ui_pause
    ;;
  *)
    click_window 50 91
    profile_ui_pause
    ;;
  esac
  profile_ui_type "$text"
}

# check_message <text|encrypted> <value>
# Asks the homeserver whether the body (or, for an encrypted room, a
# ciphertext) arrived. The server is the only witness that the send path really
# ran: a typed message box says nothing about whether Enter reached it.
check_message() {
  local mode=$1 value=$2
  case $mode in
  encrypted)
    python3 "$here/profile-homeserver.py" --dir "$hs_dir" \
      --check-encrypted "$value" >>"$PROFILE_DATA/logs/homeserver.log" 2>&1
    ;;
  *)
    python3 "$here/profile-homeserver.py" --dir "$hs_dir" \
      --check-text "$value" >>"$PROFILE_DATA/logs/homeserver.log" 2>&1
    ;;
  esac
}

# send_message <text> <text|encrypted> [room-id-for-encrypted]
# Types into the message box, sends, and asks the server. The software-render
# notice can appear over the message box after the room has drawn its first
# frames, so each attempt dismisses it first; if the server never saw the
# message, the next attempt is the one that gets past it.
send_message() {
  local text=$1 mode=$2 value=${3:-$1} attempt strategy
  local -a strategies=(shortcut click low)
  for attempt in 1 2 3; do
    strategy=${strategies[attempt - 1]}
    dismiss_render_notice
    type_message "$text" "$strategy"
    profile_ui_pause
    profile_ui_shot "composer-$attempt"
    profile_ui_keys Return
    profile_ui_pause 6
    profile_ui_shot "after-send-$attempt"
    if check_message "$mode" "$value"; then
      profile_log "sent ($mode) via $strategy: $text"
      return 0
    fi
    profile_warn "send attempt $attempt ($strategy) did not reach the homeserver"
  done
  return 1
}

# open_room <name>
# The quick switcher (Ctrl+K) is the keyboard path to a conversation: it
# filters the room list as the name is typed, and Enter opens the first match.
open_room() {
  profile_ui_keys ctrl+k
  profile_ui_pause
  profile_ui_type "$1"
  profile_ui_pause 2
  profile_ui_keys Return
  profile_ui_pause 4
}

# scroll_room <up-pages>
# PageUp in the timeline requests older events from the server, so each page
# runs the sync ingest and the timeline model again.
scroll_room() {
  local pages=${1:-3} _
  for _ in $(seq 1 "$pages"); do
    profile_ui_keys Page_Up
    profile_ui_pause 2
  done
  profile_ui_keys Page_Down
  profile_ui_pause
}

# navigate_switcher
# The quick switcher's own navigation, which opening a room by name never
# reaches: open_room types a name and presses Enter, so it only ever touches the
# first row of the list. Here the list is driven with the bindings the switcher
# documents for its dialogs — Ctrl+J/Ctrl+K step the highlight while the query
# keeps focus, the arrows and Page Up/Page Down move it in the list, Ctrl+Home
# and Ctrl+End jump to the ends, and Tab/Shift+Tab jump between the ROOMS,
# PEOPLE and SPACES sections. That runs the result model's section map, the
# scroll-into-view path and the row clamping at both ends of the list.
navigate_switcher() {
  local _
  profile_ui_keys ctrl+k
  profile_ui_pause 2
  # One letter matches rows in more than one section, so there is a list to step
  # through and section starts to jump between.
  profile_ui_type e
  profile_ui_pause 2
  profile_ui_shot switcher-filter
  for _ in 1 2 3; do
    profile_ui_keys ctrl+j
    profile_ui_pause
  done
  for _ in 1 2; do
    profile_ui_keys ctrl+k
    profile_ui_pause
  done
  profile_ui_keys Down Down Up
  profile_ui_pause
  profile_ui_keys Page_Down Page_Up
  profile_ui_pause
  # Ctrl+End/Ctrl+Home select the last and first rows, the two ends where the
  # clamping in selectRow() has work to do.
  profile_ui_keys ctrl+End ctrl+Home
  profile_ui_pause
  profile_ui_keys Tab Tab shift+Tab
  profile_ui_pause
  profile_ui_shot switcher-navigation
  profile_ui_keys Escape
  profile_ui_pause 2

  # Command mode is the same popup with a second list: the action rows instead
  # of the room rows, filtered on the labels and keywords of the actions. The
  # stray Backspaces at the end empty the query, which is the key that leaves
  # command mode again, and Escape closes the popup from there.
  profile_ui_keys ctrl+shift+k
  profile_ui_pause 2
  profile_ui_type 'them'
  profile_ui_pause 2
  profile_ui_shot switcher-command
  for _ in 1 2 3; do
    profile_ui_keys ctrl+j
    profile_ui_pause
  done
  profile_ui_keys ctrl+k
  profile_ui_pause
  for _ in 1 2 3 4 5; do
    profile_ui_keys BackSpace
    profile_ui_pause
  done
  profile_ui_shot switcher-command-left
  profile_ui_keys Escape
  profile_ui_pause 2
}

driver_client() {
  prefill_homeserver
  profile_ui_launch "$bin" --backend=rust || return 1
  profile_ui_pause 6
  profile_ui_titles
  profile_ui_shot login-screen

  # The login form is a live surface: it probes the server, then lays out the
  # account fields. A click that lands before the layout settles does nothing,
  # which costs one attempt rather than the whole session, so retry a couple of
  # times with the field offsets nudged before giving up on the timeline.
  local attempt variant
  for attempt in 1 2 3; do
    variant=$((attempt == 1 ? 1 : 2))
    sign_in "$variant"
    if wait_for_login "${PROFILE_UI_LOGIN_WAIT:-60}"; then
      logged_in=true
      : >"$work/signed-in"
      profile_log 'signed in to the training homeserver'
      break
    fi
    profile_warn "sign-in attempt $attempt did not complete"
    profile_ui_shot "login-failed-$attempt"
    profile_ui_keys Escape
    profile_ui_pause 2
  done
  if [[ $logged_in != true ]]; then
    profile_warn 'the client did not finish signing in; the rest of the workload will not cover the timeline'
    profile_ui_titles
    profile_ui_kill
    return 1
  fi
  profile_ui_pause 4
  profile_ui_titles
  profile_ui_shot signed-in
  dismiss_render_notice

  # The room list and each room's timeline: the seeded rooms differ in content
  # (plain text, code blocks, quotes, mentions, media), so opening all of them
  # runs every message delegate at least once. The screenshots show what the
  # window was showing when each step typed into it.
  open_room media
  profile_ui_shot room-media
  scroll_room 3
  profile_ui_titles
  open_room engineering
  profile_ui_shot room-engineering
  scroll_room 2
  open_room general
  profile_ui_shot room-general
  scroll_room 2
  open_room direct
  profile_ui_shot room-direct
  scroll_room 2

  # Navigation inside the quick switcher itself, and its command mode.
  navigate_switcher

  # Find in the loaded timeline (Ctrl+F), then step through the matches.
  profile_ui_keys ctrl+f
  profile_ui_pause
  profile_ui_type 'quick brown'
  profile_ui_pause 2
  profile_ui_keys Return Return Return
  profile_ui_pause
  profile_ui_keys Escape
  profile_ui_pause

  # The side panels: people and pinned messages build their own models.
  profile_ui_keys ctrl+u
  profile_ui_pause 2
  profile_ui_keys ctrl+u
  profile_ui_pause
  profile_ui_keys ctrl+shift+p
  profile_ui_pause 2
  profile_ui_keys ctrl+shift+p
  profile_ui_pause

  # Global message search: the local full-text index, built from the synced
  # events, answers this query.
  profile_ui_keys ctrl+shift+f
  profile_ui_pause 2
  profile_ui_type 'profiling'
  profile_ui_pause 4
  profile_ui_titles
  profile_ui_shot global-search
  profile_ui_keys Escape
  profile_ui_pause

  # Compose and send. The message box is clicked directly — the timeline keeps
  # keyboard focus after a room opens, and a Quick window drops keys typed into
  # a control without active focus — then Enter sends, which runs the composer,
  # the SDK send path and the local echo reconciliation. The homeserver confirms
  # it, because a filled message box alone proves nothing.
  send_message "$marker" text

  # The seeded encrypted room: opening it makes the client establish its Olm
  # sessions and share a Megolm session, and sending here encrypts the message
  # itself. The homeserver check looks for the ciphertext, because the server
  # cannot read the body of an encrypted event.
  if [[ -n ${PROFILE_MATRIX_SECURE_ROOM_ID:-} ]]; then
    open_room secure
    profile_ui_shot room-secure
    send_message "$encrypted_marker" encrypted "$PROFILE_MATRIX_SECURE_ROOM_ID"
  fi

  # Misspellings in the composer make the spell checker tokenise, look words up
  # in the dictionary and build suggestion lists. Nothing is sent: select all
  # and delete leaves the composer the way the next step expects it.
  type_message 'teh quikc brownn fox recieve seperate ocasion'
  profile_ui_pause 3
  profile_ui_shot spell-check
  profile_ui_keys ctrl+a BackSpace
  profile_ui_pause

  # The formatting toolbar and the emoji picker, both opened from the composer.
  profile_ui_keys ctrl+shift+g
  profile_ui_pause 2
  profile_ui_titles
  profile_ui_keys Escape
  profile_ui_pause

  # Settings, keyboard shortcuts, the activity centre and saved messages: each
  # is a separate QML surface with its own models.
  profile_ui_keys ctrl+comma
  profile_ui_pause 3
  profile_ui_titles
  profile_ui_shot settings
  local _
  for _ in 1 2 3 4 5 6; do
    profile_ui_keys ctrl+j
    profile_ui_pause
  done
  profile_ui_keys Escape
  profile_ui_pause
  profile_ui_keys ctrl+slash
  profile_ui_pause 2
  profile_ui_keys Escape
  profile_ui_pause
  profile_ui_keys ctrl+shift+i
  profile_ui_pause 3
  profile_ui_keys Escape
  profile_ui_pause
  profile_ui_keys ctrl+alt+s
  profile_ui_pause 2
  profile_ui_keys Escape
  profile_ui_pause

  # Zoom and the layout switch relayout the whole window.
  profile_ui_keys ctrl+plus ctrl+plus ctrl+minus ctrl+0
  profile_ui_pause

  profile_ui_titles
  profile_ui_kill
}

if [[ ${PROFILE_GUI:-false} == true && $hs_ready == true ]]; then
  profile_ui_session driver_client || profile_warn 'the client workload did not complete'
  # The driver runs in a subshell, so its variables never reach this one. The
  # file it writes on a successful sign-in is the signal that the checks below
  # are worth running at all.
  if [[ -f $work/signed-in ]] && python3 "$here/profile-homeserver.py" \
    --dir "$hs_dir" --check-text "$marker" >>"$PROFILE_DATA/logs/homeserver.log" 2>&1; then
    profile_log "the client sent its message ($marker)"
  else
    profile_warn 'the client did not send its message; the composer or the send path was not reached'
  fi
  if [[ -n ${PROFILE_MATRIX_SECURE_ROOM_ID:-} ]]; then
    if python3 "$here/profile-homeserver.py" --dir "$hs_dir" \
      --check-encrypted "$PROFILE_MATRIX_SECURE_ROOM_ID" \
      >>"$PROFILE_DATA/logs/homeserver.log" 2>&1; then
      profile_log "the client encrypted and sent its message in the secure room ($encrypted_marker)"
    else
      profile_warn 'the client did not deliver an encrypted message to the secure room'
    fi
  fi
fi

# Stop the throwaway server; its database is training state only.
if [[ -d $hs_dir ]]; then
  python3 "$here/profile-homeserver.py" --dir "$hs_dir" --stop \
    >>"$PROFILE_DATA/logs/homeserver.log" 2>&1 || true
fi
