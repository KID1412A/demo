# Source from interactive zsh only. No PATH shim, no retry after exec.
if [[ -o interactive ]] && (( ! $+functions[codex] && ! $+aliases[codex] )); then
  function codex {
    if [[ ! -t 0 || ! -t 1 || -z ${ITERM_SESSION_ID:-} || ! -r "$HOME/.codex/observer_entry.py" || ! -r "$HOME/.codex/statusline.py" || ! -x /usr/bin/python3 ]]; then
      command codex "$@"
      return $?
    fi
    /usr/bin/python3 -I -B -c '
import os, sys
try:
    sys.path.insert(0, os.path.expanduser("~/.codex"))
    import observer_entry
    observer_entry.main()
except Exception:
    os.execvp("codex", ["codex", *sys.argv[1:]])
' "$@"
  }
fi
