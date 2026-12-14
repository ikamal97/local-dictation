# Audio & Hybrid Prompt Modes

Local Dictation keeps **Transcript** mode as the default (`fn`, `fn fn`, clipboard save/restore, and privacy behavior are unchanged unless you opt in).

When you enable **Audio Prompts** in **Settings → Audio Prompts**, you can capture local 16 kHz mono 16-bit PCM `.wav` prompts for audio-capable AI composers without losing clipboard safety or default dictation behavior.

## Modes

| Mode | What it does |
|---|---|
| **Transcript** (default) | Transcribes, cleans up, and inserts text at the cursor. Clipboard is restored after pasting. |
| **Audio only (WAV)** | Records a temporary local `.wav` using the existing microphone buffer (no ASR/cleanup required, no text inserted) and copies the `.wav` file URL to the clipboard so you can press `⌘V` to attach (auto-copy is toggleable in Settings). |
| **Transcript + Audio (Hybrid)** | Inserts the cleaned transcript at the cursor **and** produces a temporary local `.wav`, then copies the `.wav` file URL to the clipboard right after the text paste completes so you can press `⌘V` to attach. If transcription fails or returns empty while speech was captured, the `.wav` handoff is still preserved. |

## Opt-in Controls & Shortcuts

Turn on **Settings → Audio Prompts → Enable audio & hybrid prompt modes** (off by default). You can keep **Default fn mode** set to **Transcript** and trigger audio/hybrid takes only when needed:

| Control / Shortcut | Action |
|---|---|
| `⌥` + `fn` | Hold (push-to-talk) or double-tap (hands-free) for an **Audio-only (WAV)** prompt (`esc` cancels) |
| `⌃` + `fn` | Hold (push-to-talk) or double-tap (hands-free) for a **Hybrid (Transcript + Audio)** prompt (`esc` cancels) |
| `⌃⌘A` | **Explicit WAV file handoff** — copies the active `.wav` as a native file URL (`public.file-url`) to the clipboard |
| `⌃⌘R` | **Manual attach fallback** — reveals and selects the active `.wav` in Finder |
| Menu bar → **Audio Prompts** | Start/stop recording, switch default `fn` mode, Copy WAV File, Reveal in Finder, or Discard |
| Floating handoff pill / Home card | Drag the WAV chip directly into a composer, click **Copy File**, click **Reveal**, or dismiss/discard |

If another app already owns `⌃⌘A` or `⌃⌘R`, Settings displays which shortcut conflicted and all actions remain available from the menu bar, Home card, and floating handoff pill.

## Local WAV Handoff & Manual Attach Fallback

Local Dictation **does not** equate a file path string or a transcript with a native audio attachment, and never drives external app UIs or auto-submits prompts:

1. **Explicit file paste (`Copy File` / `⌃⌘A`)**: writes the `.wav` as a native file URL object (`NSURL` / `public.file-url`)—the same format Finder copies—and never puts a plain text path string on the clipboard. Press `⌘V` yourself in a composer that supports pasted audio files.
2. **Drag-and-drop**: drag the waveform chip from the floating handoff pill or Home card directly onto a composer drop target.
3. **Manual attach fallback (`Reveal` / `⌃⌘R`)**: reveals the `.wav` in Finder so you can drag it into any app or select it from a composer's file picker.

## Privacy, Clipboard Safety & Temporary File Lifetime

- **Clipboard safety**: Default `fn` transcript dictation always saves and restores your clipboard. When Audio Prompts are enabled with **Automatically copy audio WAV to clipboard** on (default once opted in), audio-only takes copy the native `.wav` file URL (`public.file-url`) immediately and hybrid takes copy it 0.5 s after pasting the transcript (backing off if you copied something else in the meantime, or restoring your previous clipboard if the WAV was discarded). Turn off auto-copy in Settings if you prefer manual copy only (`⌃⌘A` / **Copy File**). Copying a missing or expired WAV never clears your clipboard.
- **Temporary file location**: Private per-user temp directory (`$TMPDIR/LocalDictation/audio-prompts/`, `0700` dir, `0600` WAV files).
- **Retention**:
  - **History on**: up to **15 minutes**, max **5** temporary files (50 MB cap).
  - **History off**: **single active file** only (previous temp WAV deleted immediately on the next take) with a **5-minute** TTL; audio-only takes never write to `history.sqlite` or `recordings/`.
- **Immediate cleanup**: Cancelled takes write nothing. Temporary WAVs are purged on **Discard**, **Clear History**, app launch, and app quit.

## Codex macOS Composer Compatibility Test (Synthetic Audio Only)

Direct automated verification against a Codex macOS app composer was not run during development (no standalone Codex macOS app was present in `/Applications`, and automated UI driving / prompt submission is intentionally avoided). Run this quick manual check on-device using synthetic audio only (no personal recordings, no need to send a prompt):

1. Generate a 1-second synthetic 440 Hz test WAV (16 kHz mono PCM):
   ```sh
   python3 -c '
   import math, struct, wave
   with wave.open("/tmp/local-dictation-synthetic-test.wav", "w") as w:
       w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
       w.writeframes(b"".join(struct.pack("<h", int(8000 * math.sin(2*math.pi*440*i/16000))) for i in range(16000)))
   '
   ```
2. Build and launch the branch app with `LOCALDICTATION_DEMO_AUDIO=/tmp/local-dictation-synthetic-test.wav` (do not overwrite your installed `/Applications/LocalDictation.app`), enable **Settings → Audio Prompts**, and run one **Audio-only** take (hold `⌥+fn` for ~1 s) and one **Hybrid** take (hold `⌃+fn` for ~1 s).
3. Open your target Codex macOS composer (do **not** submit the prompt) and test each handoff path:
   - **Paste File**: Click **Copy File** (or press `⌃⌘A`), focus the composer, and press `⌘V`. Confirm whether a native audio attachment chip/file appears (plain text path text does **not** count as native attachment).
   - **Drag-and-Drop**: Drag the WAV chip from the floating pill or Home card onto the composer.
   - **Manual Attach Fallback**: Click **Reveal** (or press `⌃⌘R`), then drag from Finder or select the file in the composer's attach picker.
4. Remove the synthetic test file (`rm -f /tmp/local-dictation-synthetic-test.wav`) and click **Discard** (or quit the test build) to confirm the temporary WAV is removed from `$TMPDIR/LocalDictation/audio-prompts/`.
