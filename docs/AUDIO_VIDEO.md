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
the user presses Play after the download finishes. Video renders through AVKit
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
extension so cache eviction and refresh cannot remove its active bytes.
AVFoundation forbids every external media reference, including local reference
movies and references to web resources. There is no web player or transcoding
service. Playback and its temporary file are released when leaving the preview,
disconnecting or backgrounding; returning from the background reloads the open
preview paused at its previous timestamp without autoplaying. While the app is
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
