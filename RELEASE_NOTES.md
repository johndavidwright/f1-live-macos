# F1 Live 0.2.10

Preview release for macOS 14 or later, supporting Apple-silicon and Intel Macs.

## Highlights

- Fixes multi-race session notifications so later weekends no longer overwrite reminders for the next race, and keeps remaining reminders intact when turning off Session or Fantasy reminders independently.
- Keeps the menu bar icon in sync when a Sprint or Race finishes, shows `<1m` in the final minute before a session starts, and clamps the dashboard height to fit 13-inch displays without clipping the footer.
- Preserves first-run favorite driver selection when standings aren’t published yet (such as during the off-season), improves live timing status and lap totals across non-race and red-flagged sessions, and adds a **Remove Credentials** option in Settings even while awaiting Keychain approval.
- Cuts idle background wakeups when the popover is closed and hardens API caching, URL validation, and Swift 6 concurrency safety.

F1 Live remains free. The calendar, standings, circuit maps, qualifying results, countdowns, Fantasy deadlines, and reminders work without an OpenF1 account. OpenF1 subscriptions are managed directly by OpenF1.

If you have version 0.2.0 or later, choose **Check for Updates…** in F1 Live to download and install this release. New users and users on 0.1.0 can install the universal ZIP using `INSTALL.md`.

## Known limitation

This preview is ad-hoc signed and not notarized. Follow `INSTALL.md` to approve its first launch through macOS Privacy & Security. Updates may require renewed access to saved OpenF1 credentials through **Authorize Saved Credentials** in Settings.
