# SeekDive

**A voice and text assistant for macOS, powered by DeepSeek.** SeekDive reads the active window, uses on-device OCR, and lets the model choose actions. It requires macOS 26, a local signing identity and your own API key.

SeekDive 是独立社区项目的 macOS 桌面助手原型。用文字或连续中文听写交代任务，由 DeepSeek 决定下一步。应用可读取前台窗口的辅助功能控件，在本机识别画面文字，并在核对目标后操作窗口。它与 DeepSeek、Apple 均无官方隶属关系。

## 交互方式

- 点一次麦克风开始连续听写，停顿后发送一句。执行期间可以用语音或文字修改要求，也可以点停止。
- 用 ⌃⇧空格在主窗口和置顶小条之间切换。执行进度在小条中可见，文字结果和截图可留在桌面查看。
- 模型根据当前界面的控件、相对位置和可见状态决定下一步。点击后重新读取字段，区分临时选择与最终回填。应用可能误判结果，请自行核对重要操作。

## 构建

需要 macOS 26、支持该系统 SDK 的 Xcode 或命令行工具。打开项目根目录后，可先做静态检查，不需要签名或 API Key。

```sh
./check.sh
```

在本机钥匙串准备可用的代码签名身份。可通过 `security find-identity -v -p codesigning` 在本机查看，复制自己证书对应的 40 位 SHA-1 公开指纹。将下面命令中的占位符替换为该指纹。不要填 API Key 或私钥。

```sh
SEEKDIVE_SIGN_ID='<证书公开指纹>' ./build.sh
```

首次构建后，脚本在本机保存指纹供 `./build.sh` 复用。请先退出程序再更新。主程序和内嵌 XPC 凭据组件使用同一签名身份并相互核验。若需要独立应用标识，首次构建前修改 Info.plist 中的 CFBundleIdentifier，凭据服务和钥匙串条目将随之隔离。改变标识或签名可能需要重新授权。

## 使用与风险

1. 打开 `Release/SeekDive.app`，在设置里填写自己的 DeepSeek 官方 API Key。密钥存于登录钥匙串。每步模型调用可能产生费用，复杂任务可能连续请求多次。
2. 按需启用 macOS 辅助功能和屏幕录制。首次打开可能申请麦克风访问，点麦克风后才会收音。中文听写需要系统语音资源。书签检索依赖 Chrome 本机配置。
3. 输入任务或打开麦克风。持续听写会自动发送停顿后的语句，周围人声可能被当作指令。可点击停止任务或关闭麦克风。应用可能直接点击、写入或提交内容。先在无敏感数据的测试环境试用，已执行的操作无法靠停止撤销。

任务、补充、最近三轮对话摘要和相关界面文字会发给官方 DeepSeek 接口，包含辅助功能读取的文本及本机 OCR 结果。单帧图片上传、文件正文分享及剪贴板访问默认关闭。开启后设置持续生效。请勿处理凭据、机密或未获分享授权的内容。分享屏幕时注意浮窗显示的结果和截图。

定向鼠标事件依赖未公开的 CoreGraphics 符号 `CGEventSetWindowLocation` 和 `CGEventGetWindowLocation`，缺失时相关点击不可用。钥匙串静默读取使用已弃用的 SecKeychain 接口。系统升级可能影响这些功能。

**Privacy and cost.** Model requests can include visible text, commands and recent conversation excerpts. Screenshot upload, file content sharing and clipboard access are off by default. Actions may take effect immediately. Test with non-sensitive data. Model calls can incur charges.

## 许可证

[MIT](LICENSE) · Copyright © 2026 SeekDive Contributors
