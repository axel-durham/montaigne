# Montaigne — Personal Magazine & Substack Reading App (iOS / SwiftUI)

Faithfully inspired by Celine Nguyen’s [*why don’t we have more personal software?*](https://www.personalcanon.com/p/why-dont-we-have-more-personal-software), **Montaigne** is a focused native iOS reading app for **magazines, Substack newsletters, and longform essays**.

*(Book, Kindle, and Notion sync code has been preserved separately on the `book-app` branch so Montaigne stays true to Celine’s magazine & essay vision.)*

Zero external dependencies — built purely with **SwiftUI**, **SwiftData**, **PDFKit**, and **WebKit** (`iOS 17+`).

---

## Features

- **Habit-First Explore Screen**
  - Compact **Continue reading** card at the top showing both your in-progress essay and current magazine issue (with fanned 3-cover artwork) to nudge completion over discovery.
  - Instagram-Stories-style **Publications** strip with lock indicators on subscriber publications and tinted `New issue` / `N new` badges (pre-seeded with *personal canon*, *The Atlantic*, *NYT Magazine*, *NYT Books & Opinion*, *The New Yorker*, *The Paris Review*, *Bookforum*, and *The New York Review of Books*).
  - Inline **Reading diary** horizontal strip right on Explore.
- **Color-Washed Magazine Issue Playlists & Offline Downloads**
  - Each magazine issue opens as a full-bleed k-means color-washed playlist with a fanned 3-cover hero, borderless article rows, checkmarked read thumbnails, and per-article quote counts.
  - **Download Issue** uses a hidden `WKWebView` attached to `WKWebsiteDataStore.default()`—reusing your in-app subscriber sessions (Substack paid posts, *The Atlantic*, *NYT*, etc.)—and includes optional **SF Public Library (Flipster)** offline issue import for *The New Yorker*, *The Atlantic*, and *NYRB*.
- **Editorial Reader & Morphing Floating Glass Toolbar**
  - Crisp white reading sheet framed inside the article’s subtle k-means tint.
  - **Clean Reader Mode** (refined serif typography, tap any paragraph to save a quote) & **Live Web Mode** (authenticated `WKWebView` with floating **Save quote** / **Copy** pill).
  - **Morphing Liquid Glass Bottom Bar**: tap the cover thumbnail to smoothly morph into a **`Your library · 1 of N ↑ ↓`** stepper; scroll down to collapse into a minimal **`domain.com 👓`** pill; tap `❝` for a dedicated k-means tinted **per-article quotes** view.
- **Hobonichi-Inspired Reading Diary (0 → 1, No Streak Guilt)**
  - **Month view**: edge-to-edge zero-gap calendar grid where any single essay save or quote fills the day’s square with cover art (blank quiet days, quiet `N DAYS OF MONTAIGNE` footer).
  - **Week view**: `WEEK of ...` serif headers with horizontal scrolling day-card strips.
  - **Day detail**: full-bleed translucent k-means wash, cover artwork switcher, `← Date →` page-turning arrows, horizontal paging quote carousel (`• • • ✦ • • •`), and collapsible saved links.
- **Emergence-Inspired Color-Shifting Quote Browser**
  - Scroll through passages grouped by time (`Today`, `Yesterday`, `This week`) while the entire viewport shifts continuously through luminous pastel washes matching each quote’s k-means palette.
  - Multiple quotes from the same piece collapse cleanly behind an expandable `N more quotes` pill.
- **Floating Glass Tab Bar**
  - `Library`, `Quotes`, `Lists`, and `Explore` inside a translucent pill, paired with a dedicated circular `+` button to save any link, Substack, or magazine feed.

---

## Running on Your iPhone (Xcode on macOS)

1. Open `Montaigne.xcodeproj` in **Xcode 16+** on your Mac.
2. Select the **Montaigne** project → **Signing & Capabilities** → choose your Apple ID under **Team** and adjust the **Bundle Identifier** if needed.
3. Connect your iPhone (or choose an iOS Simulator) and press **⌘R** to build and run.
4. Tap the top-right profile icon on **Explore** to connect your Substack subscriptions, magazine logins, or SF Public Library card.
