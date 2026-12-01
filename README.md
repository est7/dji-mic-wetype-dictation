# dji-mic-wetype-dictation

Use the button on a DJI Mic receiver as a hands-free dictation key for
[WeType (微信输入法)](https://z.weixin.qq.com/) on macOS, with a one-shot
"send" press after each dictation.

| Press | What happens |
|---|---|
| 1st | `Fn`: WeType starts dictating. Speak as long as you like. |
| 2nd | `Fn`: WeType stops and inserts the text. Once WeType's panel has closed, a ready overlay (in WeType's own panel style) and a chime appear. |
| 3rd, within 4 s | `Enter`: sends the message. |
| no press for 4 s | The overlay disappears. Nothing is typed. |

The send window closes early, without typing anything, if you switch apps,
press `Enter` or `Esc` on the keyboard, start another dictation, or WeType
quits. It never opens when WeType did not insert anything: when no text field
was focused (it shows "已复制·粘贴即可使用"), or when it shows an error.
Pressing `Esc` while dictating cancels the session.

No daemon or login item. Karabiner-Elements sends the keys. A small helper
process runs only from a button press until its session ends. The helper needs
no Accessibility, Input Monitoring or Screen Recording permission.

## Requirements

- macOS 13 or later
- [WeType](https://z.weixin.qq.com/) with voice input bound to `Fn`
- [Karabiner-Elements](https://karabiner-elements.pqrs.org/) (tested with 16.3.0 and 17.0.0)
- A DJI Mic receiver whose button sends Volume Up. The rule targets the DJI Mic
  Mini receiver ("Wireless Mic Rx", vendor id `11427`, product id `16401`).
  For another receiver, change the `device_if` identifiers in the rule. Karabiner-EventViewer → Devices lists them.

## Install

1. Install the helper into `~/.local/bin`, the path the rule calls:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/est7/dji-mic-wetype-dictation/main/install.sh | sh
   ```

   Or download `dji-mic-wetype-dictation-macos-universal.tar.gz` from
   [Releases](https://github.com/est7/dji-mic-wetype-dictation/releases) and copy
   the binary to `~/.local/bin/`. A browser download is quarantined. Clear the quarantine flag with
   `xattr -d com.apple.quarantine ~/.local/bin/dji-mic-wetype-dictation`.

2. Import the Karabiner rule. Open this URL, or paste it into Safari:

   ```
   karabiner://karabiner/assets/complex_modifications/import?url=https://raw.githubusercontent.com/est7/dji-mic-wetype-dictation/main/karabiner/dji-mic-wetype-dictation.json
   ```

   Then enable "DJI Mic button: WeType dictation toggle, then one-shot send" in
   Karabiner-Elements → Complex Modifications.

3. In Karabiner-Elements → Devices, turn on "Modify events" for the DJI receiver.

## How it works

WeType holds an IOKit power assertion named `WeType Voice Input Recording`
from the start of a dictation until it has delivered the final text. Here is what happens on each press.

- **Start or stop (`Fn`).** When no send window is open, the rule sends `Fn` and starts
  `dji-mic-wetype-dictation watch` in the background. The watcher polls the
  assertion every 25 ms. It needs no extra permission for this.
- **Opening the send window.** When the assertion is released, the same app
  is still frontmost, and WeType's voice panel has closed, the watcher writes
  an absolute deadline (`wetype_send_until`, epoch ms) into a Karabiner
  variable. It confirms the write before it shows the overlay. If the panel is
  still up after 500 ms, WeType showed a clipboard toast or an error instead
  of inserting text, and no send window opens. The panel check reads window
  metadata only, so it needs no Screen Recording permission.
- **Sending (`Enter`).** A button press before the deadline sends `Enter`. The
  same Karabiner manipulator zeroes the deadline, so the send works once only.
- **Ending early.** When the window closes early, the watcher zeroes the
  deadline itself. Once the deadline passes, Karabiner ignores it, so a stale
  helper can never send anything.
- **Concurrent presses.** A file lock lets only one watcher track a dictation
  at a time. The stop press finds the lock taken and exits at once.

Presses before the deadline exists are plain `Fn`, so extra presses while
WeType is still finishing can never send a premature `Enter`.

## Diagnostics

```sh
log stream --predicate 'subsystem == "dji-mic-wetype-dictation"'
```

Each session logs `watch started`, `ready: send window until <ms>` and
`watch finished: <reason>`. The reasons are `dismissed`, `expired`,
`focusChanged`, `newDictation`, `nothingInserted`, `cancelled`, `noAssertion`,
`weTypeGone`, `armFailed` and `queryFailed`.

## Build from source

```sh
scripts/build.sh test      # session policy and CLI path tests
scripts/build.sh check     # Karabiner rule structure (+ Karabiner lint when installed)
scripts/build.sh install   # build and copy to ~/.local/bin
scripts/build.sh dist      # universal release archive in dist/
```

## Limitations

- The helper relies on WeType's power assertion name and the behaviour of
  WeType's voice panel (tested with WeType 3.0.1 and 3.0.2). A WeType update could change
  either one.
- Only a physical `Esc` key cancels. A key that another Karabiner rule turns
  into `Esc` is not seen by this rule.
- An `Esc` in the first few hundred milliseconds after the start press, before
  the helper is listening, does not cancel the session.

## License

MIT. Not affiliated with DJI, Tencent or WeType.
