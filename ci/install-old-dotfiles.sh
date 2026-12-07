#!/usr/bin/env bash
# Rebuilds a Mac's pre-migration state: the old linker.sh setup from
# github.com/nickhoffman/dotfiles at a pinned commit, cloned to ~/src/dotfiles
# like on the real Macs. CI only: this changes the machine it runs on.
set -euo pipefail
: "${OLD_DOTFILES_SHA:?set OLD_DOTFILES_SHA}"

if [[ "${CI:-}" != "true" ]]; then
  echo "Refusing to run outside CI." >&2
  exit 1
fi

# Prints a timestamped phase header, so the log shows how long each phase took.
phase() { echo "### [$(date -u +%H:%M:%S)] $*"; }

# Runs a command, killing it after N seconds (macOS has no timeout(1)).
with_time_limit() { local secs=$1; shift; perl -e 'alarm shift; exec @ARGV' "$secs" "$@"; }

repo="$HOME/src/dotfiles"
git clone https://github.com/nickhoffman/dotfiles "$repo"
git -C "$repo" checkout --quiet "$OLD_DOTFILES_SHA"

# linker.sh requires a writable /usr/local/bin.
sudo mkdir -p /usr/local/bin
sudo chown "$(id -un)" /usr/local/bin

phase "Installing the Mac apps whose preferences linker.sh imports"
# Not iTerm2 (replaced by Ghostty) or MeetingBar (a private fork on the work Mac).
apps=(ghostty rectangle alt-tab alfred bartender cleanshot)
# Downloads sometimes fail on runners; retry a few times.
for attempt in 1 2 3; do
  with_time_limit 900 brew install --cask "${apps[@]}" && break
  [[ $attempt -eq 3 ]] && exit 1
  echo "Cask install failed (attempt $attempt); retrying in 20s"; sleep 20
done

phase "Launching each app once so it writes its first-run preferences"
# Open by path: right after install, Launch Services may not know the app names yet.
# Clear the quarantine mark first, as clicking "Open" in Gatekeeper's first-launch
# prompt does; otherwise `open` waits on that prompt. Quit with signals, not
# osascript, which can wait on an Apple Events permission prompt. Preferences go
# through cfprefsd, which saves them even when the app is killed. Alfred and
# Bartender put their major version in the app name, so match any version.
launch_failures=()
for path in /Applications/{Ghostty,Rectangle,AltTab,"Alfred "*,"Bartender "*,"CleanShot X"}.app; do
  name=$(basename "$path" .app)
  xattr -dr com.apple.quarantine "$path" 2>/dev/null || true
  if with_time_limit 30 open -g "$path"; then
    sleep 10
    if pgrep -f "$path/Contents/MacOS/" > /dev/null; then running=yes; else running=no; fi
    echo "Launched $name (still running after 10s: $running)"
    [[ $running == yes ]] || launch_failures+=("$name (exited within 10s)")
  else
    echo "ERROR: could not launch $path"
    launch_failures+=("$name (open failed or timed out)")
  fi
  pkill -TERM -f "$path/Contents/MacOS/" || true
  sleep 2
  pkill -KILL -f "$path/Contents/MacOS/" || true
done

phase "Installing oh-my-zsh (unattended)"
RUNZSH=no CHSH=no sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended

phase "Running linker.sh, answering y to every prompt"
# Homebrew reads stdin and swallowed every answer meant for later prompts.
# A person doesn't type during `brew install`, so give brew no input.
shims="$RUNNER_TEMP/shims"
mkdir -p "$shims"
printf '#!/bin/sh\nexec %s "$@" < /dev/null\n' "$(command -v brew)" > "$shims/brew"
chmod +x "$shims/brew"
export PATH="$shims:$PATH"

# On the personal Mac ~/.config is a symlink into the repo. The runner comes
# with its own ~/.config, which linker.sh would skip, so move it aside.
# LAYOUT=real-config keeps the runner's ~/.config, so linker.sh skips it (a
# Mac where ~/.config existed before linker.sh ran).
if [[ "${LAYOUT:-personal}" == personal && -d "$HOME/.config" && ! -L "$HOME/.config" ]]; then
  mv "$HOME/.config" "$RUNNER_TEMP/runner-dot-config"
fi

# Entries of home/ that already exist as real directories are skipped by linker.sh.
preexisting=()
for f in "$repo"/home/.[^.]*; do
  t="$HOME/$(basename "$f")"
  if [[ -d $t && ! -L $t ]]; then preexisting+=("$(basename "$f")"); fi
done
echo "Already directories, linker.sh will skip: ${preexisting[*]:-none}"

# linker.sh reads single keypresses (read -n 1), so send y's with no newlines.
# The input is finite on purpose: an endless `yes` kept the pipeline running
# after linker.sh exited.
cd "$repo"
set +eo pipefail
perl -e 'print "y" x 100000' | with_time_limit 1800 ./linker.sh
status=${PIPESTATUS[1]}
set -eo pipefail
phase "linker.sh exit status: $status"
if [[ $status -ne 0 ]]; then
  for f in ${launch_failures[@]+"${launch_failures[@]}"}; do echo "ERROR: app launch failed: $f"; done
  exit "$status"
fi

phase "Checking that every prompt was answered y"
failed=0
for f in "$repo"/home/.[^.]*; do
  b=$(basename "$f"); t="$HOME/$b"
  if [[ " ${preexisting[*]:-} " == *" $b "* ]]; then continue; fi
  if [[ "$(readlink "$t" || true)" != "$f" ]]; then
    echo "ERROR: ~/$b is not a symlink to $f"; failed=1
  fi
done
for f in "$repo"/bin/*; do
  t="/usr/local/bin/$(basename "$f")"
  [[ "$(readlink "$t" || true)" == "$f" ]] || { echo "ERROR: $t is not a symlink to $f"; failed=1; }
done
[[ -d "$HOME/.asdf/installs/ruby" ]] || { echo "ERROR: asdf Ruby was not installed"; failed=1; }
for f in ${launch_failures[@]+"${launch_failures[@]}"}; do echo "ERROR: app launch failed: $f"; failed=1; done
exit "$failed"
