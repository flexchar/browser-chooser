# Browser Chooser

I keep separate browser profiles for personal and work, and I got tired of opening a link in the wrong one. Browser Chooser puts a small menu beside the pointer so I can choose the right profile with a click or a number key. It's my independent Swift/AppKit successor inspired by [Browserosaurus](https://github.com/will-stone/browserosaurus), not a fork or an affiliated project.

I've been enjoying prompting my AI agent, Codex, on the side to build small, practical tools that help me as I go, without getting in the way. Part of me misses spending days learning a language, a framework and its tooling, then building something myself and knowing every line. Yet here we are :)

![Browser Chooser menu with demo profiles](docs/screenshots/chooser.png)

A lookalike login link stops in red. The number has to be pressed twice before it opens.

![Phishing warning for a lookalike login link from Outlook](docs/screenshots/phishing.png)

*Demo profiles. `example.com` and a made-up host, not my browser data.*

## Setup

One command builds it, puts it in Applications, and opens it. It does not change which app opens your links.

```sh
./scripts/setup.sh
```

In the window, click **Use this for web links**. macOS may ask you to confirm. Then click any link and press a number.

You need macOS 13 and Xcode, or the Swift toolchain, because the command builds the app on your Mac. There isn't a downloaded app yet.

![The setup window, before web links open here](docs/screenshots/url-entry.png)

## What it does

- Offers local Chrome and Microsoft Edge profiles plus Safari for `http` and `https` links and local HTML files. HTML files always open the chooser, even when their path contains a saved routing domain. Other custom app schemes stay with their own handlers.
- Shows the destination above the list, with the registrable domain in bold and the path or query dimmed under it, and the full URL in a tooltip. Wrapped Microsoft Safe Links show the embedded destination marked as wrapped. Click a row, press `1` to `9`, press Return for the highlighted row, or press Escape to cancel.
- Highlights a suggested profile at the top with a "suggested" marker when built-in keywords match the decoded URL and no routing rule applies. Hints never auto-open, and saved routing rules always win.
- Learns which profiles you pick for unmatched links (smart list, using salted SHA-256 site, trusted-account, and sender-verified `host+app` hashes in local preferences) and bubbles up to two learned profiles (`usual` and `used`) to the top of the chooser without auto-opening. Frontmost-app fallbacks are display-only and never train or match `host+app` keys. Can be toggled or cleared in Settings.
- Handles `mailto:` links with a dedicated chooser beside the pointer: copy the address by default (Return or `1`), or hand the link to installed Proton Mail, Apple Mail, Gmail in Personal Edge, or Outlook. Missing apps are hidden. Set the Gmail account with `defaults write dk.lvc.browserchooser gmailAuthUser you@example.com`; without it Gmail uses your first signed-in account.
- Puts Personal Edge first, then JOE, Lumifone, Heat Harmony, PadelYard and LVC Chrome when those profiles are available. Other profiles keep their discovered order, and DS-TTA Chrome goes last.
- Stays running in the background without a Dock icon or Cmd-Tab entry, so the chooser opens in about 0.15 s. A pick hands the link straight to the running browser, which comes to the front in about 0.2-0.3 s.
- For a Notion page link, offers the installed Notion app first, then JOE Chrome and the other browsers. The app uses whichever accounts are signed into Notion. A saved route for that page pauses so you can choose, with a warning in the chooser. Notion's own link setting may still redirect a browser choice into its app.
- Can send an exact host, a path within it, or a link containing a configured domain straight to a chosen profile. If that profile is unavailable, the chooser opens with a warning.
- Checks links offline before you open them for lookalike domains, impersonated brands, spoofed Safe Links wrappers, raw IPs, link shorteners, plain HTTP, credential-lure words on unseen domains, risky TLDs, and first visits. Also checks `mailto:` recipient domains for lookalikes.
- Opens the setup window when launched without a link. That window is also where you turn it on for web links, and where you can try one URL.

Chrome and Edge profile names come from local browser metadata when the chooser opens. The app does not read cookies or account credentials.

## Routing rules

Open Settings from the chooser gear, the manual URL window, or `⌘,`. Paste a web URL or enter a host such as `work.example.com`, choose a discovered profile, and save. Leave **Path prefix** empty for every path on that host, or enter one such as `/acme` for a narrower rule. The host must match exactly, so a subdomain needs its own rule. You can edit, disable, or delete rules in Settings.

For `github.com`, `/acme` matches `/acme` and `/acme/repo`, but not `/acme-other`. A more specific path rule wins over a host-only rule; existing host-only rules keep working. You can save multiple prefixes for the same host.

For broader routing, choose **Domain in URL** in Settings and enter a domain such as `personal.example.com`. It matches that domain or its subdomains when they appear in the link's host, path, query, or an email address in the link. It won't match `notpersonal.example.com` or `personal.example.com.evil.test`. Exact host and path rules take priority. You only save the domain, not the link or email address.

For the loosest match, choose **Text anywhere in URL** and enter a word such as `joejuice`. Any link whose decoded text contains it matches, including `joejuice.sharepoint.com`, `joejuice-my.sharepoint.com` and `name@joejuice.com`. Host and Domain in URL rules win over it. On the command line, use `--url-text` instead of `--url-domain`.

To route links for a specific signed-in account (for example `authuser=`, `login_hint=`, or `email=` on HTTPS Google Workspace or OAuth links) without routing the entire domain, choose **Account in URL (authuser / login_hint)** in Settings or pass `--url-account` on the command line. Account rules take priority over host rules on HTTPS links, require exact unambiguous matches, auto-open only on trusted identity/Workspace HTTPS hosts, and open the chooser everywhere else.

[Microsoft Safe Links](https://learn.microsoft.com/en-us/defender-office-365/safe-links-about) may wrap a web link for checking when you click it. For a recognized HTTPS Safe Link, Browser Chooser checks its embedded HTTP/HTTPS destination against these same routing rules. A wrapped link to `work.example.com` can follow that rule, but the original Safe Link opens in the selected browser, keeping Microsoft's check in the path. A wrapped Notion page also opens in a browser, never directly in the Notion app. Other Outlook links get no special route. Unrecognized wrappers are treated like ordinary links; malformed recognized Safe Links and links without a matching rule open the chooser. There's no catch-all Outlook rule, and the wrapper, email data, and tracking parameters aren't saved or logged.

Once you've built the app, there's a command line path too:

```sh
APP='build/Browser Chooser.app/Contents/MacOS/BrowserChooser'
"$APP" --add-rule work.example.com --profile chrome:Default
"$APP" --add-rule github.com --path-prefix /acme --profile chrome:Default
"$APP" --add-rule personal.example.com --url-domain --profile edge:Default
"$APP" --add-rule team@example.com --url-account --profile "chrome:Profile 3"
"$APP" --explain-route https://github.com/acme/repo
"$APP" --explain-route https://example.com --source-app-bundle com.example.app
"$APP" --explain-route '/path/to/report.html'
"$APP" --history-report --days 7
```

`--explain-route` is a dry run and doesn't open a browser; it matches the app's full rule, guard, and smart-list evaluation and reports `chooser` for a local HTML file. `--history-report [--days 1..7] [--json]` reads the opt-in 7-day local link log (off by default; enable in Settings) and lists auto-route candidates and split sites. `"$APP" --settings` opens Settings.

## Phishing guard

Browser Chooser runs offline checks on every unwrapped web link (and `mailto:` recipient domains) before opening it. It never contacts the clicked URL or host before you choose a browser, never logs URLs, and never reads browser history, cookies, or credentials.

- First visits show a small grey "first visit" chip. A domain is remembered only after you open it from the chooser, stored locally in `~/Library/Application Support/BrowserChooser/` as salted SHA-256 hashes (no plaintext domains on disk). Domains covered by a routing rule or profile hint count as known.
- Warnings (shorteners, plain HTTP, raw IPs, non-standard ports, `user@host`, redirect query parameters, or login/payment lure words on unseen domains) add an amber header accent with the reasons.
- High-risk matches (IDN/punycode, mixed scripts, homoglyphs, lookalikes of protected domains, brand names inside a different domain, or fake Safe Links wrappers) show a red header band, pause matching auto-routes, clear row preselection, disable Return, and require pressing a number key twice (or clicking) to open anyway. Escape always cancels.

You can toggle the guard in Settings. An optional online check (off by default) queries `https://rdap.org/domain/<registrable-domain>` asynchronously with a 1.5 s timeout to flag domains registered within the last 30 days, caching hashed results on disk for 7 days. It sends only the registrable domain, never subdomains, paths, or query parameters.

## Where settings live

The installed app uses `UserDefaults.standard` for the `dk.lvc.browserchooser` application domain, normally stored at `~/Library/Preferences/dk.lvc.browserchooser.plist`. The `routingRules.v1` key holds JSON-encoded data: each rule saves a `host` (also used for Domain in URL, Text in URL, and Account in URL rules), an optional `pathPrefix`, a browser/profile directory `profileID`, an `enabled` flag, and an optional `matchKind`. Older rules without `matchKind` remain exact-host rules. Learned smart-list scores live under `smartPicks.v1` keyed by salted SHA-256 hashes (never plaintext hosts or emails). When the optional 7-day link log is turned on in Settings (`historyLog.enabled`), sanitized entries (normalized host, trusted-host HTTPS `accountHint`, `sourceApp`, optional sender bundle ID/resolution flag, matched smart-key kind, chosen row index, and chosen profile — never full URLs, paths, or query tokens) are written with `0600` permissions to `~/Library/Application Support/BrowserChooser/open-history.jsonl`, excluded from backups, auto-pruned past 7 days, and deleted immediately if you turn logging off. Everything stays local and is never uploaded to GitHub.

An enabled exact-host rule matches that host for both HTTP and HTTPS links, and its path prefix if set. Links without a matching enabled rule open the chooser. If the browser or saved profile directory isn't available, the chooser opens with a warning. App updates keep the same preferences; when moving to another Mac, check the profile IDs because its browser directories may differ.

Settings is the safest place to edit rules. macOS caches preferences, so don't hand-edit the plist. Once you've saved a rule, quit Browser Chooser and back up the whole app preferences domain to a private file outside this repo:

```sh
defaults export dk.lvc.browserchooser "$HOME/browser-chooser-settings.plist"
```

To restore it, quit the app, then run:

```sh
defaults import dk.lvc.browserchooser "$HOME/browser-chooser-settings.plist"
```

The backup can reveal sites you route, so keep it private. Importing may replace current preferences; reopen the app and check the rules afterward.

## Build and try it

`./scripts/setup.sh` is the short path. These are the same steps, one at a time. You need macOS 13 or later, Swift 6, and a valid Apple Development or Developer ID Application signing identity. There isn't a notarized download yet.

```sh
swift test
./scripts/build-app.sh
./scripts/trial-url.sh
```

The build script creates `build/Browser Chooser.app` and signs it with the only valid matching identity it finds. If you have more than one, set `BROWSER_CHOOSER_SIGN_IDENTITY` to the identity fingerprint. The trial opens `https://example.com` by default, or another web URL passed as its first argument. It doesn't change your default browser.

To install the signed build in `/Applications` and check link delivery:

```sh
./scripts/install-app.sh
open -a '/Applications/Browser Chooser.app' 'https://example.com'
```

The install script registers the app but doesn't make it your default browser, HTML opener, or mailto handler. On my Mac, it didn't appear in the System Settings default browser menu. After checking that links reach the installed app, you can set it as the default for web links, local HTML files, and `mailto:` links with:

```sh
swift scripts/set-default-browser.swift --apply
swift scripts/set-default-html.swift --apply
swift scripts/set-default-mailto.swift --apply
```

The first helper reads back both web handlers. The second sets Browser Chooser as the opener for local HTML files and reads back that association. The third sets it as the `mailto:` handler (running it without `--apply` only checks the current handler). None of these helpers change other custom-scheme handlers.

To start it quietly at login, so even the first link after a reboot is fast, load the included LaunchAgent. It runs the app with `--background`, which skips the manual URL window:

```sh
cp scripts/local.browser-chooser.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.browser-chooser.plist
```

To undo it, run `launchctl bootout gui/$(id -u)/local.browser-chooser` and move the plist to the Trash.

macOS may ask for **Files & Folders** access to read Chrome and Edge profile names. If the chooser can't read profiles, allow Browser Chooser in **System Settings > Privacy & Security > Files & Folders**, then fully quit and reopen it.

This is a source-built personal project. I've tested profile discovery, URL validation, chooser selection, launch into installed profiles, and default web link routing locally. There are still rough edges, so feel free to poke around.

MIT licensed. See [LICENSE](LICENSE).
