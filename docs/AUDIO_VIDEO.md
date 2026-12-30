# Audio and video previews

RemoteFiles recognizes MP4, M4V, MOV, 3GP and 3G2 video files, and MP3,
M4A/M4B, AAC, WAV/WAVE, AIFF/AIF/AIFC, CAF, FLAC and AC3/EAC3 audio files.
Playback depends on the codecs supported by the device. A damaged file or
unsupported codec shows a retryable explanation with the option to use
**Save Original to Files** and open the file in another app. AVI, MKV, WebM and
network playlists are outside the native preview scope.

Opening a file downloads it through the existing authenticated, cancellable
SFTP resource pipeline, capped at 128 MiB per file. While downloading, a progress
bar and live received/total sizes are shown (for example, `18.4 MB / 63.1 MB`).
The sizes use decimal KB/MB/GB and a shared unit. The SFTP file handle supplies
the total; if it is unavailable or a growing file exceeds it, the UI reports only
bytes downloaded. EOF supplies the actual final size. Cache hits report completion
immediately, and the screen switches to preparing the preview after transfer.

An MP4, M4V, MOV, 3GP or 3G2 video that isn't cached is shown while it downloads. It is still one
download, on one channel and one open file handle, into the same protected file. Only its order follows
the player: bytes the player is waiting for come first, then those after them, then whatever was passed
over. No byte is fetched twice, so a video watched to its end uses the data it always did, and the
finished file is the copy the cache keeps. Leaving earlier ends the download and keeps nothing.
The host key, identity, sign-in, canonical path, file type and size limit are checked before the player is
given the file. The file's size and modification time must stay as they were when it was opened: they are
looked at while it downloads and at the end, and a change stops the video with a retryable explanation,
after which a retry waits for the whole file. A lost connection stops the video with its own
explanation, and a retry goes on from the same place. Such a download fails after 60 seconds without a byte
rather than 180 seconds in all, since playing may take longer than that.
The player must first find an MP4 or QuickTime file: anything else under one of those names, such as a
playlist, never reaches it. If it can't open the file early, the download finishes and the whole file is
judged as described above. All other formats, the demo, refreshes of a video already shown and servers that
don't report a size also download first.

Refreshing a video that is still downloading ends that download, so there is only ever one. The video stays on
screen, paused, with what had arrived, until the new copy is whole and has passed every check; the new copy is
never shown early. If the refresh fails, the video stays with the reason and Retry, and a failed retry keeps it
too. It still plays as far as it had arrived. Playing or seeking past that pauses it within a few seconds and says
that the rest wasn't downloaded. As with any other video, host-key, identity and sign-in failures release it at
once, and so do leaving, disconnecting and backgrounding. Going full screen during a refresh ends the
refresh, which starts again on return.

Standalone images, PDFs, audio and video check the remote file before opening,
even within the cache's five-minute freshness window. A successful live check or
transfer can report Connected; local decoding and playback preparation cannot.
If that check fails because the connection is unavailable, ended or timed out,
a fresh protected cached copy can still play with Disconnected status and the
previously loaded-copy warning. This does not extend the copy's freshness.
Unknown or changed host keys, locked or missing identities, SSH authentication
rejection, permission errors and missing files never permit this fallback.
After a reported host-key, identity or authentication failure, that window
requires successful live verification before cached playback can resume; another
network failure cannot clear the block. A security failure also releases any
media currently shown in that window. Saved-search results retain their stricter
canonical-root checks and cannot use the connectivity fallback.

Refreshes also show transfer progress above the previously loaded copy.
Playback starts only when
the user presses Play: as soon as a video is shown, or for other files after the download finishes.
While a video waits for more of its file, a progress indicator labelled “Buffering” covers it, Play/Pause
keeps working, and playback continues by itself. A note says that the rest is still downloading. Video renders through AVKit
at its own shape, as large as fits, with no black bars of its own; on a landscape
iPhone the controls sit beside it rather than beneath. The controls stay outside
the video and follow the system players' layout: a seek bar with elapsed and
remaining time, then Back 10 Seconds, Play/Pause and Forward 10 Seconds, with
**Full Screen** apart at the end of the row. Fullscreen presents the native iOS
AVPlayerViewController directly, with system controls and dismissal, using the
same player and playback position, for connected and offline copies alike.
Both inline video and audio share these accessible controls, backed by a local
AVPlayer. Audio has a filename and waveform presentation. Refresh pauses the old
copy and replaces it only after the new file passes playback validation; failed
refreshes label the previous copy. Runtime playback failures show the same
recovery guidance.

The player uses a protected temporary hard link (or copy) with the original
extension so cache eviction and refresh cannot remove its active bytes. A video shown while it downloads is
read through the download's own open file instead, with the same effect.
AVFoundation forbids every external media reference, including local reference
movies and references to web resources. This holds for a file still downloading, whose address means
nothing outside the app. There is no web player or transcoding
service. Playback and its temporary file are released when leaving the preview,
disconnecting or backgrounding; returning from the background reloads the open
preview paused at its previous timestamp without autoplaying, and downloads again a video that had not
finished downloading. Full screen does not interrupt a download. While the app is
only inactive, under Control Centre or a system prompt, playback pauses and
keeps its position. Unplugging headphones or losing the audio output route
pauses playback; a system audio interruption pauses playback and resumes only
when the system recommends resuming. Picture in Picture and background playback
are disabled. The underlying bounded resource cache follows its existing retention
policy. Cancelled preparation reports cancellation even if AVFoundation returns
its own loading error or marks the asset unplayable; it cannot publish a player.
The online and offline preview callers suppress errors from cancelled tasks.

Explore Demo includes four-second synthetic MP4/H.264/AAC and M4A/AAC examples.
They were generated locally with FFmpeg (solid purple video, white rectangle,
quiet sine tones); no user content is included. Small MP3, WAV, FLAC, AIFF,
ADTS AAC and MOV variants support codec regression tests. Hosted tests exercise real AVKit
assets, seeking, cache unlinking, cancellation, damaged refreshes, runtime
failures and background cleanup. UI tests exercise both demo formats and their
visible Play/Pause controls. On a physical iPad, generated H.264/AAC MP4 and MOV, HEVC, a
90-degree rotated video, M4A, MP3, WAV, FLAC, AIFF and ADTS AAC files all played ([18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session));
the iPhone has played photos and a rotated video ([7 November](REAL_SERVER_ACCEPTANCE.md#7-november-2026-media-and-certificate-pass)), but the rest of this codec list and other codecs still need testing on it.

## Verification

Simulator tests have decoded MP4/H.264, MOV/H.264, M4A/AAC, MP3, WAV/PCM, FLAC, AIFF/PCM and ADTS AAC. Other recognized extensions depend on the device, container and codec. Simulator playback is not proof of physical-device codec compatibility.
