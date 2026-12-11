# Browser Chooser

Lane: 💼

- Personal, independent Swift/AppKit successor inspired by Browserosaurus. Do not copy upstream code or claim this repository is a fork or affiliate.
- Scope: `http`, `https`, and `mailto` links and existing local `.html`/`.htm` files only. Always show the chooser for local HTML, even when its path contains a saved routing domain. Always show the mailto chooser for `mailto` links and never let them fall through to browsers. Leave other custom app schemes to their existing handlers.
- Never change the macOS default browser or register URL handlers without Lukas's explicit request. The local trial runs the app bundle executable directly.
- Build and verify with `timeout 300 swift test` and `timeout 300 ./scripts/build-app.sh`. Build output under `.build/` and `build/` stays untracked. Run `timeout 300 ./scripts/trial-url.sh` for an approved manual URL trial.
- Build signing uses an existing, unique valid Apple Development or Developer ID Application identity, or `BROWSER_CHOOSER_SIGN_IDENTITY` when explicitly set. Never add certificate or key material to the repo. Ad-hoc signatures caused macOS Files & Folders grants to fail after rebuilds.
- After renewing Files & Folders access, fully quit Browser Chooser before testing the signed bundle again. If switches revert, remove only its Files & Folders entry, trigger a fresh folder read, allow Chrome and Edge, then fully quit and relaunch. A running process can retain a denial even after macOS shows the switches on. Do not rebuild just to renew access.
- GUI testing requires a separate Computer Use approval. Shell builds and unit tests do not prove that a window renders or that browser selection works on screen.
- Profile display names are required in the chooser UI and may appear during an approved GUI test. Do not log profile account details, email addresses, or IDs, and never read cookies or credentials. Fake profile metadata in tests is fine.
- Local chooser preference: Edge `Default` as `Personal`, then Chrome `Default`, `Profile 7`, `Profile 3`, `Profile 6`, `Profile 4`, then the discovered order, with Chrome `Profile 2` last. Match by profile directory and never display or store account email addresses.
- For Notion page links with a page ID on official Notion hosts, show the native Notion app first when installed and Chrome `Default` first among browsers. A saved route for a Notion page pauses so Lukas can choose the app or browser. Safe Links stay wrapped and open only in browsers.
- Keep the chooser compact and place it beside the mouse pointer on that display, within its visible area. Avoid centering it on the screen.
- Use a small floating menu with slim profile rows, numbered prefixes, fixed browser and profile columns, browser icons at the far right, and a destination footer. Keep the title bar and large heading out of the chooser.
- Never remove files with `rm`. Move deletions to macOS Trash with `/usr/bin/trash`.
- The app stays resident as an `LSUIElement` agent (no Dock or Cmd-Tab entry) with Automatic Termination disabled; a cold launch per link costs about 0.5 s. Hand a link to a running Chrome or Edge by running its own binary with `--profile-directory`, never `open -n`, which sometimes stalls for seconds.
