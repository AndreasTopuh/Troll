# Troll

Troll is a **macOS-only** voice assistant built with Swift, SwiftUI and AppKit. Ask it to open an app, read a browser tab, or carry out a series of steps on your Mac. It can inspect the screen, interact with controls and report back by voice.

**Bring your own API keys for cloud services.** You choose which services to configure and pay any usage charges directly to those providers. Troll can also run task models locally through Ollama.

## What you can do

- **Talk to your Mac.** Say “Hi Troll” or double-tap Control. Troll recognizes common commands in English and Indonesian, such as “Open Calculator” and “Buka Calculator.”
- **Work across apps.** Troll uses macOS Accessibility and ScreenCaptureKit to find controls, click, type, move an app window and read content. Its tools can also read and write files and run shell commands.
- **Continue earlier tasks.** Troll keeps a daily task journal and can use recent summaries as context for follow-up requests.
- **Take breaks.** Troll Care offers activity-based reminders and a dashboard. Optional camera features use Apple Vision to detect face and body cues.

## Screenshots

**Menu bar and Analysis** · Choose a voice and task model, then review focus trends and breaks in Troll Care.

<p align="center">
  <a href="docs/screenshots/troll-menu.png"><img src="docs/screenshots/troll-menu.png" width="25%" alt="Troll menu with four model modes, wake word and reminder settings"></a>
  <a href="docs/screenshots/troll-care-analysis.png"><img src="docs/screenshots/troll-care-analysis.png" width="70%" alt="Troll Care Analysis with a focus chart, daily activity calendar and break totals"></a>
</p>

**Home and Camera** · Check the next break and eye-rest reminders, or see which cues the optional camera uses.

<p align="center">
  <a href="docs/screenshots/troll-care-home.png"><img src="docs/screenshots/troll-care-home.png" width="48%" alt="Troll Care Home with the current focus score and upcoming reminders"></a>
  <a href="docs/screenshots/troll-care-camera.png"><img src="docs/screenshots/troll-care-camera.png" width="48%" alt="Troll Care Camera showing landmark guides, eye openness and posture indicators over an obscured preview"></a>
</p>

*The Home and Camera previews were edited for privacy to hide personal notes and the camera feed.*

## Requirements

- A Mac. The Xcode project targets **macOS 14.2** and later. The development Mac must also support your version of Xcode.
- **Xcode 26.2** is the project's reference version. Use the full Xcode app to build and run.
- A microphone for voice input. A camera is optional.
- Internet access and your own credentials for each cloud service you use. For local tasks, install Ollama and a model that supports tool calling and vision.

## Choose a mode

The menu bar panel separates the voice conversation from the model that carries out tasks.

| Panel choice | Voice | Task model | What to configure |
| --- | --- | --- | --- |
| Cloud | Apple Speech and spoken replies | Claude via OpenRouter by default | `OPENROUTER_API_KEY` |
| Realtime · Cloud brain | Gemini Live | Cloud model | `GEMINI_API_KEY` and cloud credentials |
| Realtime · Local Qwen | Gemini Live | Ollama on your Mac | `GEMINI_API_KEY` and an installed Ollama model |
| Local | Apple Speech and spoken replies | Ollama on your Mac | An installed Ollama model |

Both Realtime modes send audio to Gemini Live. For the other modes, Troll can use the built-in macOS voice. Fish Audio and a local VoiceStudio server are optional.

### Configure your models

Troll reads a plain-text configuration file at launch. In Finder, press **Shift-Command-G** and open `~/Library/Application Support/`. Create the `Troll` folder if needed, then create a file named `.env` inside it. The full path is `~/Library/Application Support/Troll/.env`.

Use one `NAME=value` per line. Replace the placeholders below with your own values and include only the settings you need. Keep the file outside the repository. Quit and reopen Troll after editing it.

**Cloud example** — the first two lines select OpenRouter. Add the third line for Gemini Live.

```dotenv
TROLL_CLOUD_PROVIDER=openrouter
OPENROUTER_API_KEY=<your-openrouter-key>
GEMINI_API_KEY=<your-gemini-key>
```

For direct Amazon Bedrock access, set `TROLL_CLOUD_PROVIDER=bedrock`, `AWS_REGION` and `AWS_BEARER_TOKEN_BEDROCK` instead of the OpenRouter settings. See [TrollConfiguration.swift](leanring-buddy/Agent/TrollConfiguration.swift) for other authentication and model options.

**Local example** — run `ollama list` and use the exact name of an installed model. Troll defaults to `http://127.0.0.1:11434` for Ollama.

```dotenv
TROLL_AGENT_MODEL=<installed-model-name>
```

This sets the default for both quick replies and multi-step tasks. You can override them separately with `TROLL_QUICK_MODEL` and `TROLL_LOCAL_AGENT_MODEL`. Select **Local** in the panel if you want Ollama without Gemini Live. The first launch defaults to a cloud mode.

## Build and run

1. From the repository root, run `open leanring-buddy.xcodeproj`. The spelling of `leanring-buddy` is intentional.
2. In Xcode, select the **leanring-buddy** app scheme and **My Mac**. Choose your development team under **Signing & Capabilities** and use a unique bundle identifier if signing requires one.
3. Press **Command-R**. Open Troll from the menu bar and select the mode you configured.
4. Complete the permission checks below, then click **Start**. If macOS asks you to quit and reopen the app, run it again from Xcode.
5. Double-tap **Control** and try “Open Calculator.” Double-tap Control again or press **Esc** to stop an active interaction. Click the Dock icon to open Troll Care.

### Permissions

The setup panel checks **Microphone** for voice input, **Accessibility** for shortcuts and desktop control, and **Screen Recording** for screenshots. After granting Screen Recording, click **Grant** beside **Screen Content** so Troll can verify capture with ScreenCaptureKit.

Allow **Speech Recognition** when prompted for Apple Speech. “Hi Troll” requires on-device English (US) recognition. If it is unavailable, use the Control shortcut. You can disable wake-word listening in the panel.

Depending on the features you use, macOS may also request **Camera** for Troll Care, **Automation** for controlling other apps, or access to **Calendars** and **Reminders**. Review grants in **System Settings → Privacy & Security**.

## Privacy and limitations

- **Supervise desktop actions.** Troll can change files and interact with other apps. Some actions prompt for confirmation, but others run immediately. Stopping a task cannot undo completed actions.
- **Review what leaves your Mac.** Cloud requests can include speech, transcripts, screenshots, page text and tool results. Local mode selects a local task model. Apple Speech may require a network connection, and configured cloud credentials can enable daily journal summaries even in Local mode.
- **Keep local records private.** Task journals live in `~/Library/Application Support/Troll/memory/`. The debug log at `~/Library/Logs/Troll/troll.log` can contain task details. Review both before sharing diagnostics.
- **Check the result.** Browser reading depends on the accessibility information exposed by the app. Content that has not loaded may be missing. Multi-step tasks can fail, particularly with smaller local models.

## Credits and license

- **[Clicky](https://github.com/farzaa/clicky)** by Farza provided selected macOS components that Troll retains, including the Apple Speech and AssemblyAI transcription providers and the ScreenCaptureKit screen capture utility.
- **TrackerMode** provided the wellbeing and attention-scoring logic ported to Swift for Troll Care.
- **Troll** adds a multi-step desktop agent, real-time voice conversations through Gemini Live, persistent task memory and model integrations with Ollama, OpenRouter and Amazon Bedrock.

Clicky was released under the MIT License. The original copyright and permission notices are preserved in [LICENSE](LICENSE).
