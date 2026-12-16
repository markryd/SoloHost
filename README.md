# SoloHost

A completely vibe-coded minimal macOS host for a single Audio Unit plugin, such as Helix Stadium Native.
It opens straight into the plugin's own window. Audio settings stay hidden until you ask for them.

## Build

Needs the Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh            # builds build/SoloHost.app
./build.sh --install  # also copies it to ~/Applications
```

## Use

- The first launch opens **Audio Settings**. Choose the plugin, the input device and channel, and the output device and channels. Then click **Apply**.
- Later launches open only the plugin window and start audio with the saved settings.
- Press **Cmd+,** to open Audio Settings again. Its meters show the input level and the plugin's output level.
- Closing the plugin window quits the app.
- macOS asks once for microphone access. Without it, the input is silent.

## Where things are saved

- Audio settings: the app's user defaults (`local.solohost`).
- Plugin state (your current tone and presets): `~/Library/Application Support/SoloHost/`. It is saved when you quit and every two minutes.
- Log: `~/Library/Logs/SoloHost.log`.

## Notes

- If the input and output are different devices, the app combines them into a private aggregate device, so one clock drives both.
- The app hosts Audio Units only, not VST3. Most Mac plugins, Helix included, install an Audio Unit version.
