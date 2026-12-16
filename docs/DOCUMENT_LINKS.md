# Relative document links

Only a user tap in rendered Markdown or HTML previews starts a remote document navigation request.
`DocumentPolicy` retains relative link actions for the injected reader handler;
unsafe schemes, absolute remote paths and scheme-relative URLs lose their actions.
HTTP/HTTPS links keep the existing explicit external-open behavior.

## Links that leave the app

A document chooses its links' text, so the text can name one site while the link goes to
another. Most web links are honest and open in the browser on one tap. A link is confirmed
first, with the host it really goes to and its whole address, when:

- its text shows a web address on a different host (every address shown has to be the
  destination's, and an address's host is its first name, not one in its path or query), such as `[https://bank.example](https://evil.example/)`
  or the same thing in an HTML file. `www.` is ignored, a bare name ending like a file
  (`README.md`) is taken as a file name, and a name written in another script to look like the
  real one counts as different;
- or it is plain `http`, which others on the network can read and change.

This applies to rendered Markdown, rich Markdown and HTML previews. In the two web previews the
app reads the link's text from its own isolated script world; the page's scripts still never
run. The app knows the tapped link's address, not which link it was, so it reads every link to
that address and asks if any of them calls for it, or if there are more than 32. The text is read as laid out, so spacing and hidden elements don't count. This is a check on text, not a guarantee: styling can still draw text the app does not read as an address, and a label that names a site in words has nothing to compare. A link with no text to compare, such as one around an image, opens as before unless it is
`http`. Plain `http` links in PDFs also ask for confirmation before opening externally.

## Offline documents

Relative links in saved Markdown use the local Offline library, without a transport
or resource resolver. Folder members resolve only within their own saved snapshot;
parent paths cannot leave its root. Individually saved documents resolve only to
other individual copies from the same saved connection route. Links never choose
an overlapping snapshot, another account or an edited connection route. Paths use
the saved source directory, decode percent escapes once and preserve filename bytes.

Same-document and linked Markdown heading fragments work locally. Native Back
restores the previous reader’s in-memory position. Missing or excluded targets,
unsupported types, queries and folder escapes keep the current reader and explain
the failure. Before resolving a file link, the store checks that its source has
not been updated or removed since opening; otherwise reopen the source. Every
destination opens the latest committed copy through the existing verified local lease.
No missing target is fetched automatically. Markdown images remain placeholders;
static HTML/SVG and media resource policies are unchanged. See
[offline files and folders](OFFLINE_FILES.md) for storage and lifecycle details.

## Connected documents

Relative paths resolve from the canonical source document directory. SFTP resolves
both the connection's starting directory and source document with REALPATH before
lexical resolution. `..` may reach a parent within that starting directory, but
cannot leave it. Percent escapes decode exactly once. Unicode and spaces are
preserved. Names are separated at the slash byte, as the server separates them,
so a `..` next to a combining mark or joiner is still a `..`. The target is
canonicalized again and must be a regular file within
the canonical starting directory. Symlinks outside it fail before navigation.
Markdown, supported UTF-8 text/source, images, PDFs, supported audio/video files and [certificate files](CERTIFICATE_PREVIEWS.md) are valid destinations.

Linked entries carry their canonical navigation root. Text reads and refreshes
recheck the target against that root through `readDocumentFile`, so replacing an
already opened target with an escaping symlink cannot make a subsequent refresh
read outside the boundary. Media keeps its existing, stricter parent-directory
resource-download policy. Automatic Markdown image paths remain confined to the
source document's own directory tree; enabling document parent links does not
widen image access.

The transport also re-resolves the canonical root and target after opening and
reads metadata through the open file handle, which detects a stable namespace
replacement before bytes move. This remains a client policy for a trusted SSH
server, not an atomic filesystem jail: portable SFTP v3 has no descriptor-relative
`openat`/no-follow operation. Accounts whose namespace can be changed concurrently
by an adversary require a server-side jail, immutable root, or server helper that
performs that atomic open.

Heading fragments (`#heading`) navigate locally or accompany a relative Markdown
file link. The reader separates the fragment before asking the existing confined
transport to resolve the file; fragments never enter filesystem paths. Parsed
heading titles produce lowercase slugs, retaining letters, numbers, hyphens and
underscores and replacing whitespace with hyphens. Duplicate slugs gain `-1`,
`-2`, etc. Inline image alt text contributes to a heading's title and slug; its
outline entry reveals the first available text in that heading. Image-only
headings are omitted because they have no selectable text to reveal. Fragments
decode once; missing headings explain how to use Headings or
Find. Queries (`?download=1`) remain unsupported. Missing files, unsupported types and confinement
failures show an alert while retaining the current document. A second link,
Cancel, navigation away, session change or backgrounding cancels an in-flight
request; request IDs and session checks prevent late publication from a transport
that completes after cancellation.

Rendered and Source remember their reading positions separately. Back restores the previous position. Reopening a cached document checks its size and modification time. Use **Refresh** to reread a file that changed within the same second. Changing the document contents invalidates a saved position. Deleting a connection removes its reading history. Demo keeps no persistent history.

Physical iPhone/VoiceOver gestures, rotor and Braille acceptance remain a human
step. Simulator structural/speech evidence must be reported separately.
