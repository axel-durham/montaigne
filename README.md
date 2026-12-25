# Montaigne — Personal Longform Reading App (iOS / SwiftUI)

Inspired by Celine Nguyen’s [*why don’t we have more personal software?*](https://www.personalcanon.com/p/why-dont-we-have-more-personal-software), **Montaigne** is a personal native iOS reading app for essays, magazine issues, Substack newsletters, and synced book highlights.

Zero external dependencies — built purely with **SwiftUI**, **SwiftData**, and **WebKit** (`iOS 17+`).

---

## Features

- **Finish-First Explore Screen**
  - **Continue Reading** hero card at the very top to nudge you toward finishing essays in progress.
  - Instagram-Stories-style **Publications** row pre-seeded with **personal canon (Substack)**, **The Atlantic**, **NYT Magazine**, **NYT Books & Opinion**, **The New Yorker**, **The Paris Review**, **Bookforum**, and **The New York Review of Books**.
  - Easy **Add Substack** (by handle, `*.substack.com`, or custom domain), **Add Magazine/RSS**, or **Save Single Link**.
- **Magazine Issue Playlists & Authenticated Offline Downloads**
  - Articles are grouped into Spotify-style issue playlists with read completion progress.
  - **Download Issue** uses a hidden `WKWebView` attached to `WKWebsiteDataStore.default()`—reusing any subscriber login you signed into inside Montaigne (Substack paid posts, *The Atlantic*, *The New York Times*, etc.). Supports pause, resume, re-download, and offline cache deletion.
- **Dual-Mode Reader & Quote Saving**
  - **Clean Reader Mode**: warm New York serif typography, adjustable font size, and tap-any-paragraph quote saving.
  - **Live Web Mode**: read directly inside an authenticated `WKWebView`; selecting text brings up a floating **Save Quote** pill, and **Save Offline** captures the authenticated page cleanly into Reader Mode.
- **Hobonichi-Inspired Reading Diary (0 → 1, No Streak Guilt)**
  - Monthly Calendar Grid and Week-by-Week views.
  - Any single reading action (saving a link, highlighting a quote, or syncing a Kindle / Goodreads / Margins reading day) fills that day’s square with cover artwork; quiet days stay peacefully blank.
  - Tapping a day opens a translucent **k-means color-tinted** diary entry (ignoring white/black/grayscale unless the artwork is B&W) with a cover image switcher if you logged multiple pieces that day.
- **Color-Shifting Quote Browser**
  - Scroll through passages from Magazines, Substack, and Kindle while the background smoothly shifts to match each piece’s extracted cover palette.
  - One-tap copy or iOS Share Sheet to text quotes to friends.
- **Kindle, Goodreads & Margins Sync**
  - **Kindle Highlights (`read.amazon.com/notebook`)**: sign into Amazon once in-app and tap **Sync Highlights Now** (deduplicated across syncs; also stamps annotation dates in your Reading Diary).
  - **Kindle Reading Activity (`amazon.com/kindle/reading/insights`)**: switch to the **Reading Days** tab in Kindle Sync to stamp daily Kindle reading days into your Reading Diary—even on days without highlights.
  - **Kindle File Import fallback**: import `My Clippings.txt` or exported Kindle `.html` notebooks.
  - **Goodreads Sync**: enter your Goodreads User ID or profile URL for live RSS shelf sync (`currently-reading` & `read` with cover art and dates finished—no password required), or import `goodreads_library_export.csv`.
  - **Margins Sync**: import **Margins Book Tracker** CSV exports into your Reading Diary and **Margins Highlights** Markdown (`.md`) files into Quotes & Diary.

---

## Running on Your iPhone (Xcode on macOS)

1. Open `Montaigne.xcodeproj` in **Xcode 15 or 16+** on your Mac.
2. Select the **Montaigne** project in the navigator → **Signing & Capabilities** → choose your Apple ID under **Team** (a free Apple ID works for personal devices) and change the **Bundle Identifier** if needed (e.g. `com.yourname.montaigne`).
3. Connect your iPhone (or choose an iOS 17+/18+ Simulator) and press **⌘R** to build and run.
4. Open **Accounts & Sync** (top-left icon on Explore, or top of Library) to sign into your Substack, *Atlantic*, *NYT*, or Amazon Kindle accounts and connect Goodreads or Margins.
