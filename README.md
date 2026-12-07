# bashed-tty

A full-screen **Bash** terminal client for [Hacker News](https://news.ycombinator.com/). Browse top, new, and best stories; read comments; move through feeds; open stories in your browser; reload; and see keyboard help. This is a custom client built for the Bashed **Custom client** challenge.

![Bashed TTY showing live Hacker News stories](screenshot.jpg)

## Requirements

- Bash 3.2+ (including macOS's system Bash)
- `curl`
- `awk`, `sed`, `fold`, `stty`, `tr`, `grep`, `xargs`, `mktemp`, `chmod`, `rm`
- `open` on macOS or `xdg-open` on Linux for browser opening
- `C.UTF-8`, `UTF-8`, or `en_US.UTF-8` locale preferred; ASCII titles still work
- `jq`, **only** for `search` / in-app Hacker News full-text search

## Install

### One command

```sh
curl -fsSL https://raw.githubusercontent.com/mohith2309/bashed-tty/main/install.sh | sh
```

The installer places `bashed-tty` in `$HOME/.local/bin`. Set `INSTALL_DIR` to choose another directory. Ensure the install directory is on `PATH`.

### Manual

```sh
mkdir -p "$HOME/.local/bin"
curl -fsSL https://raw.githubusercontent.com/mohith2309/bashed-tty/main/tty_client.sh -o "$HOME/.local/bin/bashed-tty"
chmod +x "$HOME/.local/bin/bashed-tty"
```

Or clone this repository and run `./tty_client.sh`.

## Run

```sh
bashed-tty                         # top stories
bashed-tty new                     # newest
bashed-tty best                    # best
bashed-tty search "rust terminal"  # Hacker News full-text search
bashed-tty google "rust terminal"  # Google search in your browser
```

Feed commands, `search`, and `google` are CLI shortcuts; the in-app shortcuts
below are available inside the app too. `bashed-tty help` prints usage. The
full-screen client needs a real interactive terminal; `search` and `google` do
not.

## Controls

| Key | Action |
| --- | --- |
| `j` / `k`, `Down` / `Up` | Move or scroll |
| `Enter`, `Right` | Open story and comments |
| `o` | Open original story, or Hacker News discussion if no external URL |
| `s` | Open a Google search for the selected title |
| `S` | Prompt for Hacker News full-text search |
| `m` | Load 30 more stories or results |
| `Tab`, `1`, `2`, `3` | Top / new / best feeds |
| `g` / `G` | First / last |
| `r` | Reload current feed or results; in detail, reload comments |
| `?` | Help |
| `q` | Back; quit from list |
| `Esc`, `Left` | Back in detail view |

In detail view, `j/k` scrolls comments, `s` Google-searches the title, and
`Esc`, `Left`, or `q` returns to the list. `o` opens the original story URL, or
the Hacker News discussion when no external URL exists.

## Notes

- Story data comes from the public Hacker News Firebase API. No account or API key is required.
- Full-text search uses the public Hacker News Algolia search API and requires `jq`.
- `s` / `bashed-tty google QUERY` open Google in your browser; Google results are not scraped and no Google API key is required.
- HTML in comments is converted to readable plain text. Scripts are not executed.
- Feeds are cached only in a temporary directory for the current session; it is removed on exit.
- Rendering updates changed lines, renders on input rather than while idle, caches terminal size periodically, and fetches items concurrently.
- Nothing is posted, voted on, or submitted to Hacker News.

## AI usage disclosure

This project was implemented and documented with AI assistance. Automated checks run included Bash syntax checks, keyboard/rendering checks, and live Hacker News API/feed checks. Review the source before shipping or using it in another project.

## License

MIT. See [LICENSE](LICENSE).
