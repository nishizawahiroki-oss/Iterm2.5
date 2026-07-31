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

Run it by hand the same way iTerm2 does:

    HirokiCustom/scripts/it2scp-fetch.sh --host myserver --remote /data/run/out.log
