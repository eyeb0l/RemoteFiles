# HTML previews

HTML and HTM files default to Rendered and have a Source switch, matching the
Markdown/SVG reader. Rendered displays static document structure, inline CSS,
headings, lists and tables using a nonpersistent WebKit view. Its default styling
adapts to the device appearance and gives documents a mobile viewport. Authored
inline styles are retained. Rendered reading position uses text-node/UTF-16 or proportional block anchors
when switching modes, resizing the viewport, changing text size or reopening the
same revision. Source retains its own independent position. Older history and
unavailable anchors fall back to bounded coordinates. Source remains the original UTF-8 text with the existing HTML grammar,
selection, Copy Source and Save Original to Files actions.

The text transport still enforces the 2 MiB preview cap and UTF-8/control-byte
validation. HTML embedded inside Markdown uses the separately sanitized
[rich Markdown renderer](MARKDOWN_RENDERING.md); standalone HTML retains this static renderer.

This is the user-selected static document preview. Document JavaScript is
disabled, a leading Content Security Policy disables executable/embedded content,
all automatic resource requests are blocked, and the data store is ephemeral.
Linked CSS, images, fonts and scripts are not fetched over SFTP or the web.
Only explicit taps on allowed absolute HTTP/HTTPS links open externally, and relative
document links open through the same confined document-link flow as Markdown (forwarded from
an isolated app content world while document JavaScript stays disabled); other navigation and
form submission remain inactive. Internal fragment links can scroll within the current preview.
The original HTML is never rewritten for copying or export; renderer-only metadata/styles wrap
the displayed copy.

App-owned anchor inspection runs in an isolated WebKit content world with
document JavaScript still disabled. It visits at most 20,000 DOM nodes and
128 ancestors per candidate, stores only numeric locations and keeps no DOM
cache. Each inspection has a one-second deadline so a stalled WebKit process
cannot indefinitely retain a departing reader. Hidden or fixed/sticky content is not used as a reading target. Tables,
preformatted blocks and visual elements use a proportional block location.
Font-size changes scale the rendered preview, including authored CSS, through
CSS `zoom` on the wrapper's root element rather than `WKWebView.pageZoom`. On
iOS, pageZoom also scales the `device-width` layout viewport, so at accessibility
sizes the page kept its unzoomed width and ran off the right edge; root `zoom`
lays the page out within the view's width, so text and headings wrap. Previews request
WebKit's mobile content mode, because in the desktop mode it recommends on an iPad text kept its
unzoomed size and only the margins changed. Content an
author made wide, such as a fixed-width table, can still scroll sideways. The
wrapper disables CSS scroll anchoring (`overflow-anchor`) because WebKit's own
post-reflow scroll request competes with app-owned anchor restoration. The
reader waits up to five seconds for WebKit's first native layout before restoring
and tracking scrolls. DOM readiness can arrive earlier, and the first commit can
reset the native offset to the top. On a simulator that commit came 3.7–6.9 seconds after
load in four runs of five and later than 7 in the other, so the wait doesn't always cover it. Script-only pages skip this wait. Offline
HTML keeps an in-session position but still does not persist history across
launches.

An entry file containing an empty root element and a module script, such as the
React entry in the supplied screenshot, has no static page to display. The view
explains that it needs JavaScript and a running website rather than presenting a
blank preview as success. No development server is started or guessed.

Explore Demo contains Preview.html with synthetic styled text, Unicode, lists
and a table. Hosted WebKit tests check actual DOM/styles and visible pixels,
blocked document scripts/resources, and script-only entries. The UI journey
checks Rendered → Source → Copy Source → Rendered → Refresh.

## Verification

`HTMLReadingPositionTests` and `HTMLDisplayTests` run in a hosted app and cover restoration after
reflow, refresh and interruption, text size in mobile content mode, and blocked scripts and
resources. The reading-position checks passed by hand on a physical iPad
([18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)); rotation on an
iPhone has not been checked.
