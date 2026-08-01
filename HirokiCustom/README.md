# HirokiCustom

Personal customizations layered on top of upstream iTerm2, kept in one
directory so that rebasing onto upstream stays cheap.

| Branch | Feature |
| --- | --- |
| `feat/scp-cmdclick` | Cmd+click a path in an ssh session to scp it down |
| `feat/scp-progress` | Live transfer progress in the top right of the window |
| `feat/tmux-scrollback` | Keep TUI/tmux output in scrollback so it can be scrolled |
| `feat/tab-neon` | Neon outline around the active tab |

`custom/base` carries the shared pieces; `custom/hiroki` is the integration
branch that merges the four feature branches.

## scripts/it2scp-fetch.sh

The local half of the download feature. iTerm2 resolves the clicked text to an
absolute remote path and then hands host + path to this script, which:

- maps the hostname shell integration reports back to the matching
  `~/.ssh/config` alias, so ProxyJump / IdentityFile / Port are picked up
- detaches the transfer into a long lived local tmux session (`it2scp`), one
  window per transfer, so `tmux attach -t it2scp` shows every download
- asks the remote for the total size, then polls the growing local copy to
  publish percent, rate and ETA as JSON in `~/.cache/iterm2-scp/<id>.json`
- finds the file when the path iTerm2 guessed is wrong. iTerm2 builds an
  absolute path by joining the clicked text with the session's remote working
  directory, which only holds when the file sits directly under it: a log
  printed as `out.log` but living in `logs/out.log` would not be there. When
  the joined path does not exist the script walks up to the nearest ancestor
  that does, which is the working directory the join started from, and
  searches under it for the basename. One match is used, several are reported
  as ambiguous, none is an error. Bounded by `--search-depth` (default 4) and
  by 20 results so a common name cannot become a filesystem crawl.

Run it by hand the same way iTerm2 does:

    HirokiCustom/scripts/it2scp-fetch.sh --host myserver --remote /data/run/out.log

## tmux.conf

The tmux half of `feat/tmux-scrollback`. Symlink it to `~/.tmux.conf`. The
headline choices are a 200k-line `history-limit` and `mouse off`, the latter so
wheel events reach iTerm2 and scroll iTerm2’s own history rather than being
captured by tmux copy mode. Every option carries a comment explaining its
trade-off.

The app-side half is four advanced settings (Settings > Advanced, search
“scroll”), all defaulting to off:

- Copy the alternate screen into history when a full-screen app exits
- Save lines that scroll out of a scroll region that isn’t at the top of the
  screen
- Save lines removed by “delete line” at the top of the scroll region
- Keep the scroll position when typing while a full-screen app is running

### How iTerm2’s native tmux integration relates

`tmux -CC` (Shell > tmux > ...) is a different mechanism and it already solves
most of this — for tmux specifically:

- Each tmux pane becomes a real `PTYSession` with a real `LineBuffer`, so pane
  output goes into iTerm2’s own scrollback rather than into a shared screen
  that tmux repaints. Region scrolling and delete-line redraws never happen,
  because tmux is not drawing a composite screen at all.
- At attach time `TmuxWindowOpener` imports tmux’s existing scrollback with
  `capture-pane -peqJN -t %<pane> -S -<maxHistory>` (and again with `-a` for
  the alternate screen), so history that predates the attach is pulled in
  too. See `-[TmuxWindowOpener dictForRequestHistoryForWindowPane:alt:]`.
- Because each pane is a separate session, splits are real iTerm2 splits and
  the mouse wheel scrolls the pane you point at.

What `-CC` does *not* solve is the case this branch is about: a TUI running
*inside* a pane. A coding agent that takes over the alternate screen inside a
`tmux -CC` pane is still repainting a screen, and when it exits that screenful
is still discarded — the pane just happens to be backed by a real
`LineBuffer`. So the “copy the alternate screen into history when a full-screen
app exits” setting is worth turning on whether or not you use `-CC`.

Rule of thumb: use `tmux -CC` when you want tmux’s windows and splits to be
iTerm2’s windows and splits; use plain `tmux` plus `HirokiCustom/tmux.conf`
plus the advanced settings when you want tmux’s own multiplexing (detach,
remote sessions) and still want the output kept.
