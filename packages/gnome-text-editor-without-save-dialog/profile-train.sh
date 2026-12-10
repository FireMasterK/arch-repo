#!/usr/bin/env bash
# Training workload for gnome-text-editor, run by scripts/profile.sh while the
# installed build is instrumented. PROFILE_STAGE is pgo or bolt; PROFILE_ROOT
# is the DESTDIR tree (PGO) or the package root (BOLT).
set -uo pipefail
# shellcheck source=../../scripts/profile.sh
source "${PROFILE_LIB:?PROFILE_LIB is required}"

root=${PROFILE_ROOT:?PROFILE_ROOT is required}
bin=$root/usr/bin/gnome-text-editor
schemas=$root/usr/share/glib-2.0/schemas
work=$PROFILE_DATA/train

# Running from a DESTDIR tree, nothing has compiled the GSettings schema yet.
# Compile it into the private profile directory instead of the package tree so
# a timed-out or killed training run can never leave gschemas.compiled behind
# (pacman's schema trigger owns that file). GSETTINGS_SCHEMA_DIR accepts a
# search path, so the system schemas stay reachable for GTK itself.
schema_dir=$PROFILE_DATA/schemas
mkdir -p "$schema_dir" "$work"
schema_search=/usr/share/glib-2.0/schemas
if [[ -f $schemas/org.gnome.TextEditor.gschema.xml ]]; then
  if glib-compile-schemas --targetdir "$schema_dir" "$schemas" \
    >>"$PROFILE_DATA/logs/train.log" 2>&1; then
    schema_search="$schema_dir:$schema_search"
  else
    profile_warn 'could not compile the GSettings schema'
  fi
fi

export PATH="$root/usr/bin:$PATH"
export LD_LIBRARY_PATH="$root/usr/lib:$root/usr/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export XDG_DATA_DIRS="$root/usr/share:/usr/share"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PROFILE_DATA/cache}"
export GSETTINGS_SCHEMA_DIR="$schema_search"
export GI_TYPELIB_PATH="$root/usr/lib/girepository-1.0${GI_TYPELIB_PATH:+:$GI_TYPELIB_PATH}"
# The default starting page, the session and the recent-files list all belong
# to the user's real profile; a workload must neither read nor write them.
export GSETTINGS_BACKEND="${GSETTINGS_BACKEND:-dconf}"

# Cheap coverage of argument parsing, GApplication startup and the version path.
profile_run_cmd "$bin" --version
profile_run_cmd "$bin" --help

# --- documents ------------------------------------------------------------
# Each language gets its own file so GtkSourceView loads several language
# definitions, and the C file is large enough to exercise the incremental
# recoloring and the minimap-free scrolling paths on a real buffer.
doc_c=$work/highlight.c
doc_py=$work/highlight.py
doc_json=$work/highlight.json
doc_md=$work/highlight.md
doc_css=$work/highlight.css
doc_txt=$work/highlight.txt

if [[ ! -s $doc_c ]]; then
  awk 'BEGIN {
    print "#include <stdio.h>\n#include <stdlib.h>\n"
    for (i = 0; i < 1200; i++) {
      printf "static int helper_%d(int x, int y)\n{\n  int total = 0;\n", i
      printf "  for (int i = 0; i < x; i++) total += y * i;\n"
      printf "  /* the quick brown fox jumps over the lazy dog %d */\n", i
      printf "  return total;\n}\n\n"
    }
    print "int main(void)\n{\n  int sum = 0;"
    for (i = 0; i < 200; i++) printf "  sum += helper_%d(%d, %d);\n", i, i, i * 3
    print "  printf(\"%d\\n\", sum);\n  return 0;\n}"
  }' >"$doc_c"
  cat >"$doc_py" <<'PY'
"""Training document: classes, decorators, comprehensions, f-strings."""
import json
from dataclasses import dataclass


@dataclass
class Point:
    x: int
    y: int

    def norm(self) -> float:
        return (self.x ** 2 + self.y ** 2) ** 0.5


def build(n: int) -> list[Point]:
    return [Point(i, i * 2) for i in range(n)]


if __name__ == "__main__":
    points = build(500)
    print(json.dumps({"n": len(points), "first": points[0].norm():.3f}))
PY
  cat >"$doc_json" <<'JSON'
{
  "name": "training",
  "items": [1, 2, 3, 4, 5],
  "nested": {"flag": true, "value": null, "text": "the quick brown fox"}
}
JSON
  cat >"$doc_md" <<'MD'
# Training document

Some **bold** and *italic* text, a [link](https://example.com), and a list:

- one
- two
- three

```c
int main(void) { return 0; }
```
MD
  cat >"$doc_css" <<'CSS'
:root {
  --accent: #3584e4;
}

window.background {
  background-color: #fafafa;
  color: rgba(0, 0, 0, 0.8);
}
CSS
  awk 'BEGIN {
    for (i = 0; i < 40000; i++)
      printf "line %d: the quick brown fox jumps over the lazy dog %d\n", i, i * 7
  }' >"$doc_txt"
fi

# --- Wayland session ------------------------------------------------------
# Weston runs the GDK Wayland backend, which the X11 session below cannot
# reach. It takes no synthetic input, so it only covers startup, the document
# load and the drawing path.
if [[ ${PROFILE_GUI:-false} == true ]]; then
  profile_gui_session "$bin" --standalone "$doc_c"
fi

# --- interactive sessions -------------------------------------------------
# Everything below is driven with keys and clicks on a private X server. The
# driver functions run inside profile_ui_session, which owns the X server, the
# session bus and the application's lifetime.

# Opening documents, typing, undo/redo and saving. The save is also the proof
# that the synthetic input reached the buffer: the file on disk changes.
driver_edit() {
  cp -f "$doc_py" "$work/edit.py"
  profile_ui_launch "$bin" --standalone "$work/edit.py" || return 1
  profile_ui_pause 2

  # Move around the buffer and edit at the top of the document.
  profile_ui_keys ctrl+Home
  profile_ui_type $'# typed by the profiling workload\n'
  profile_ui_pause
  profile_ui_keys ctrl+End
  profile_ui_type $'\nprint("appended")\n'
  profile_ui_pause
  # Undo/redo walk the undo manager, which re-runs the buffer change handlers.
  profile_ui_keys ctrl+z ctrl+z ctrl+z
  profile_ui_pause
  profile_ui_keys ctrl+shift+z ctrl+shift+z
  profile_ui_pause
  # Select all, copy, paste over the selection: clipboard, selection and
  # replace paths in one step.
  profile_ui_keys ctrl+a ctrl+c
  profile_ui_pause
  profile_ui_keys ctrl+End Return
  profile_ui_keys ctrl+v
  profile_ui_pause

  # Save writes the modified buffer through the GtkSourceFile saver.
  profile_ui_keys ctrl+s
  profile_ui_pause 3
  if grep -q 'typed by the profiling workload' "$work/edit.py"; then
    profile_log 'the edit workload saved its changes'
  else
    profile_warn 'the edit workload could not save; synthetic input may not be reaching the buffer'
  fi

  # Indentation, tab handling and delete-line shortcuts.
  profile_ui_keys ctrl+Home
  profile_ui_keys Tab Tab space
  profile_ui_pause
  profile_ui_keys ctrl+k
  profile_ui_keys End BackSpace BackSpace
  profile_ui_pause

  profile_ui_kill
}

# The primary menu, the preferences dialog, the shortcuts window and the about
# dialog: every one of these is a separate code path with its own widgets.
driver_dialogs() {
  profile_ui_launch "$bin" --standalone "$doc_c" || return 1
  profile_ui_pause 2

  # F10 opens the primary menu; walking it with the arrow keys builds every
  # menu item and its accelerator. Enter on Preferences opens the dialog.
  profile_ui_keys F10
  profile_ui_pause
  profile_ui_titles
  profile_ui_keys Down Down Down Down Down Down Down Down
  profile_ui_pause
  profile_ui_keys Escape
  profile_ui_pause

  # Ctrl+, is the documented accelerator for the preferences dialog. Tab
  # through the rows and toggle a few switches, then leave with Escape.
  profile_ui_keys ctrl+comma
  profile_ui_pause 2
  profile_ui_titles
  local _
  for _ in 1 2 3 4 5 6; do
    profile_ui_keys Tab
    profile_ui_pause
  done
  profile_ui_keys space
  profile_ui_pause
  profile_ui_keys Tab space Tab space
  profile_ui_pause
  profile_ui_keys Escape
  profile_ui_pause

  # App-level actions are exported on the session bus, so they can be invoked
  # without knowing where their widgets are.
  gapplication action org.gnome.TextEditor app.shortcuts >>"$_PROFILE_UI_DIR/actions.log" 2>&1
  profile_ui_pause 2
  profile_ui_titles
  profile_ui_keys Escape
  profile_ui_pause
  gapplication action org.gnome.TextEditor app.about >>"$_PROFILE_UI_DIR/actions.log" 2>&1
  profile_ui_pause 2
  profile_ui_titles
  profile_ui_keys Escape
  profile_ui_pause 2

  # Fullscreen and back exercises the window state machine.
  profile_ui_keys F11
  profile_ui_pause
  profile_ui_keys F11
  profile_ui_pause

  # A second window: a new EditorWindow and its own page/settings objects.
  profile_ui_keys ctrl+n
  profile_ui_pause 2
  profile_ui_titles
  profile_ui_type $'a second window\n'
  profile_ui_pause

  profile_ui_kill
}

# Search and replace over a large buffer, the open popover and the style scheme
# (which recolors every visible line).
driver_search() {
  profile_ui_launch "$bin" --standalone "$doc_txt" "$doc_json" "$doc_md" || return 1
  profile_ui_pause 3

  # Search: type a query that has thousands of matches, step through them.
  profile_ui_keys ctrl+f
  profile_ui_pause
  profile_ui_type 'quick brown'
  profile_ui_pause 2
  profile_ui_keys Return Return Return
  profile_ui_pause
  # The search entry has toggles for case, whole word and regex.
  profile_ui_keys ctrl+f
  profile_ui_pause
  profile_ui_keys Tab Tab space Tab space
  profile_ui_pause
  profile_ui_keys Escape
  profile_ui_pause

  # A style scheme change repaints the whole buffer with the new definitions.
  local scheme
  for scheme in kate oblivion tango classic; do
    gapplication action org.gnome.TextEditor app.style-scheme "'$scheme'" \
      >>"$_PROFILE_UI_DIR/actions.log" 2>&1
    profile_ui_pause
  done

  # The tab switcher and the join/split of tabs.
  profile_ui_keys ctrl+Page_Down
  profile_ui_pause
  profile_ui_keys ctrl+Page_Up
  profile_ui_pause

  profile_ui_kill
}

if [[ ${PROFILE_GUI:-false} == true ]]; then
  profile_ui_session driver_edit || profile_warn 'the edit workload did not complete'
  profile_ui_session driver_dialogs || profile_warn 'the dialog workload did not complete'
  profile_ui_session driver_search || profile_warn 'the search workload did not complete'
fi
