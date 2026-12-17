# 隐私与安全 · Privacy and security

## 使用前

SeekDive 会把任务和相关界面文字发送到 DeepSeek 的官方接口。开启麦克风后，周围的人声也可能触发任务。先关闭含敏感信息的窗口，用专门的测试文档试用。助手可以直接操作前台窗口，已发生的写入和提交无法通过停止撤销。

| 内容 | 处理方式 |
| --- | --- |
| 音频 | 本机转写。定稿文字可能随任务发给模型。 |
| 窗口 | 辅助功能和本机 OCR 读取的文字可能进入请求。上传窗口单帧图片需另开开关。 |
| 文件和剪贴板 | 正文读取与剪贴板工具默认关闭。文件名、目录名和已经显示的内容仍可能出现在模型上下文里。 |
| 凭据 | API 密钥存入本机钥匙串，官方接口请求通过认证头使用密钥。文字过滤只能识别部分常见格式，不能清除截图中的秘密。 |

关闭分享会阻止对应工具的新访问。后续规划请求会省略已关闭工具的直接返回内容。模型已生成的摘要、先前的指令和当前窗口仍可能包含相关信息。关掉主窗口可以清空本次本地会话，无法撤回已发送的请求。

## Reporting a security issue

Avoid posting credentials, private screenshots, raw requests, or personal details in issues. For a sensitive report, use the repository’s **Security** tab and **Report a vulnerability** if available. Reproduce the problem with synthetic data. Include the source revision, macOS version, enabled data switches, expected behavior and actual behavior. Revoke any exposed credentials with their provider.

## Runtime boundaries

The app sends task text and selected screen text to the DeepSeek API. Local dictation can capture nearby speech. On-device OCR can supply visible text even when image uploads are off. File names and folder names can appear in search results even when document sharing is off. The model may act directly on the foreground window. A stop command cannot undo a delivered action.

The API key is stored in the local Keychain and used in the authentication header. Pattern matching can miss sensitive text and does not redact image pixels. Disabling a sharing switch blocks new tool access and removes that tool’s direct results from subsequent planning requests. Summaries, instructions and visible windows can still contain related details. Previous requests cannot be recalled.
