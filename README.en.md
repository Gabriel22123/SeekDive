# SeekDive

[简体中文](README.md) · [Automated checks](.github/workflows/check.yml) · [Privacy and security](SECURITY.md) · [MIT](LICENSE)

SeekDive is a macOS desktop assistant prototype powered by DeepSeek. Type a task or speak Mandarin to read the active window, click controls, or fill in fields. You can revise a task while it runs and follow progress in a floating bar.

**Start in a window with non-sensitive test data.** The model may make mistakes and can write or submit changes directly. Stopping a task cannot undo actions already taken. DeepSeek API requests can incur charges.

## Build from source

Use macOS 26 with Xcode or Command Line Tools that include the macOS 26 SDK and Swift compiler. Run the offline checks from the repository root. These checks require neither a signing identity nor an API key.

```sh
./check.sh
```

To build the app, list the code signing identities available in your Mac’s keychain.

```sh
security find-identity -v -p codesigning
```

Choose an identity and replace the placeholder with its 40-character hexadecimal certificate fingerprint. Use only the public fingerprint here. Keep private keys and API keys out of the command.

```sh
SEEKDIVE_SIGN_ID='<certificate fingerprint>' ./build.sh
open Release/SeekDive.app
```

The first successful build saves the fingerprint locally in `.build/signing-identity`. For subsequent builds, quit SeekDive and run `./build.sh`. The app and its embedded XPC credential service use the same identity and verify each other’s signatures. To use your own app identifier, change `CFBundleIdentifier` in `Info.plist` before the first build. Changing the identifier or signature can affect Keychain access and require new permissions.

## First run

SeekDive’s interface is in Chinese. The instructions below include the labels you will see.

1. Click the gear or press **⌘,** to open Settings (设置). Enter your DeepSeek API key under **DeepSeek 官方 API Key** and click **保存并应用** (Save and Apply). SeekDive retrieves the key from your login keychain on subsequent launches. You may see a microphone prompt at startup. You can type without granting microphone access.
2. Type “Rewrite ‘Go for a walk in the park at ten on Saturday’ as a short reminder. Reply with text only.” Press **Return** and look for the reply to verify your connection.
3. To test reading the screen, open a blank document in TextEdit and type “Blue kite”. Leave it visible and ask SeekDive, “Read the two words in the TextEdit window. Leave the document unchanged.” Compare the result with the original.

| Feature | What to enable in Settings |
| --- | --- |
| Read controls and operate other apps | Under **辅助功能** (Accessibility), click **打开系统设置** and enable the current SeekDive app. |
| On-device OCR and screenshots | Under **屏幕录制** (Screen Recording), click **申请屏幕录制权限**. Reopen the app if macOS asks. |
| Continuous Mandarin dictation | Allow microphone access and click the microphone button. macOS may download speech assets on first use. |

## Work with a running task

- **Change the task** by sending another message or speaking while the assistant works. Once the current task finishes, the next instruction starts a new task.
- **Keep listening** by clicking the microphone once. A pause of about 0.4 to 0.8 seconds ends a phrase. Short phrases with a stable preview finish sooner. Only the final transcript is sent. A long pause mid-sentence may split a request in two. Nearby speech may trigger commands. Clicking the microphone again ends dictation and leaves the active task running.
- **Take control** with your keyboard or mouse. SeekDive pauses desktop actions and can resume after about 1.8 seconds of inactivity. If it displays **等你补充**, answer the question. For a manual pause, click **继续** or say “继续” to resume.
- **Watch progress** by clicking the collapse button or pressing **⌃⇧Space**. Click the floating bar to expand it. Text and screenshots can appear on the desktop. Select **关闭所有桌面贴片** in the app menu to dismiss all results.

| Action | Effect |
| --- | --- |
| Click **停止任务** or say “停止” | Cancel the current task and keep dictation active if it was on. |
| Say “全部停止” or press **⌘.** with SeekDive in front | Cancel the task and turn off the microphone. |
| Press **⌃⇧.** (Control + Shift + Period) | Stop both the task and microphone from another app if the global shortcut registered successfully. |

Voice commands take effect once transcription finishes. Use a button or shortcut for an immediate stop. Closing the main window stops the task and dictation and clears the current session and desktop results.

## Selecting and scrolling across columns

In a blank test form with a time picker, try asking “Set the time in this form to 15:30, read back the full time, and leave the form open without submitting it.”

- The model uses the original field value, control positions, and enabled states to infer what each column does and which to select first. Some pickers hold a partial selection until another column is clicked, even if it already highlights the desired value.
- On crowded screens, SeekDive reserves some space for visible lists and takes turns sampling options from each. The app may still expose an incomplete set of controls.
- If an option is out of view, the model can target a visible, enabled list item in that column. SeekDive checks the window and target, sends one small scroll event, and prompts the model to inspect the column again to verify what moved and in which direction.
- **Check the final values in the original field and any linked fields.** A click or scroll can leave the interface unchanged. Custom controls, identical labels in adjacent columns, or incomplete accessibility data can lead to wrong selections or failed actions.

## Task memory and saved preferences

**Task memory** keeps recent tool results in memory. When the model alternates between the window list and the current view, SeekDive combines duplicate results from each tool and flags expired IDs. The model decides whether to switch windows. This reduces duplicate context. Each model request still counts toward usage. After 14 entries, the model may also receive a short summary distinguishing attempted actions from changes it has read back. Window switches, amendments, and user takeovers require a fresh observation. The summary expires when the task ends or is cancelled.

**Long-term memory** contains only preferences you add manually. Open **设置** (Settings) and choose **长期记忆** in the lower left. Try adding “Give the conclusion first, then list what needs verification.” You can edit, delete, or clear up to 20 notes of 240 characters each. SeekDive never turns conversations into saved notes automatically.

Sharing with DeepSeek is off by default. When enabled, each main planning request can include all saved preferences that pass filtering. Notes are stored as local JSON with user-only permissions and no app-level encryption. Clearing notes removes the current file and disables sharing. Earlier requests cannot be recalled, and conversation excerpts may still repeat a preference. Closing the main window clears the session and keeps saved preferences.

## Privacy and limitations

Mandarin transcription and OCR run on your Mac. Requests to DeepSeek can include your instructions, follow-up messages, excerpts from the last three exchanges, the active app name, and relevant text from Accessibility or OCR. A single task can make multiple billable requests.

The three switches under **数据分享与剪贴板** (Data Sharing and Clipboard) default to off. Changes apply to new tool access immediately and persist across tasks. Turning a switch off cannot recall requests already sent.

- **Screenshot uploads** allow a single frame of the active window to reach DeepSeek. Screenshots may contain sensitive information. With uploads disabled, on-device OCR can still send recognized text to the model.
- **Document content sharing** lets the file reader send excerpts. Even when disabled, file search can return file and parent folder names. The assistant can also open a document and send its visible text through Accessibility or OCR.
- **Clipboard access** lets the assistant send clipboard text to the model or overwrite the clipboard.

Filters can miss secrets. Keep credentials and confidential information out of view, and check the floating bar and desktop results before sharing your screen.

Bookmark search uses local Chrome profiles. Targeted mouse events depend on two undocumented CoreGraphics symbols, `CGEventSetWindowLocation` and `CGEventGetWindowLocation`. Silent Keychain reads use deprecated SecKeychain APIs. System updates may affect these features.

## Troubleshooting

- **No signing identity appears.** Set up a valid code signing certificate with its matching private key on this Mac. The build script rejects ad hoc signatures. You can still run `./check.sh`.
- **Accessibility appears enabled but actions fail.** Click **在访达中显示应用** (Show in Finder) under **辅助功能** and verify that macOS lists the current app. If an old entry points to another copy, remove that entry, drag the current app into the Accessibility list, and enable it.
- **Keychain access fails.** Unlock your login keychain. If **读取已存密钥** (Read Saved Key) appears in Settings, click it and follow the macOS prompt for SeekDive Credentials.
- **Dictation fails to start.** Check microphone access, the input device, and Mandarin dictation settings. Allow the speech assets to finish installing.
- **A global shortcut is unavailable.** Use the window controls if another app has claimed the shortcut.

## Checks and feedback

`./check.sh` validates shell scripts, property lists, and Swift types. Its offline tests use simulated data to check multi-column selection, scroll events, interruption, memory, and sensitive text handling. These checks never control the desktop and cannot guarantee that the model will complete tasks in real apps.

On branch pushes and pull requests, GitHub Actions checks Git history for common privacy risks before running the macOS tests. Run `python3 -I -B Tests/check-privacy.py` in a full clone to inspect existing commits. Review staged content, file names, commit messages and author details before pushing. Remote checks run after upload and cannot prevent initial disclosure.

To help maintainers reproduce an issue, use fictional data. Share only sanitized steps, the macOS version, source revision, and expected and actual results. Omit real screenshots, raw requests, keys, and memory files. See [Privacy and security](SECURITY.md) for sensitive reports.

SeekDive is an independent community project with no official affiliation with DeepSeek or Apple.

## License

[MIT](LICENSE) · Copyright © 2026 SeekDive Contributors
