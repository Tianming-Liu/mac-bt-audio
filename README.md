# mac-bt-audio

macOS 多路音频同步命令行原型。通过 CoreAudio Process Tap 采集系统音频，同步转发到选定的蓝牙、内置、有线或 USB 输出。每路可独立调音、静音和设置延迟。

## 构建与权限

需要 macOS 14.2 或更新版本，以及支持 Swift 6 的工具链。

```sh
swift build
swift test
.build/debug/mac-bt-audio list
```

也可以使用 `swift run mac-bt-audio list`，或运行 `swift build -c release` 后使用 `.build/release/mac-bt-audio`。

首次执行 `run` 时，按系统提示允许系统音频录制。若权限被拒绝或播放期间持续采集全零，请前往 **系统设置 → 隐私与安全性 → 屏幕与系统音频录制**，允许提示中列出的程序或终端宿主，然后退出并重新启动命令。CLI 内嵌了 `CFBundleIdentifier` 和 `NSAudioCaptureUsageDescription`，可用于核对权限归属和用途。

## 四步实机验证

1. 连接两台输出设备，运行 `.build/debug/mac-bt-audio list`。记下两台设备的数字 ID，也可用 UID。星号标记当前默认输出，数字 ID 可能在设备重连后变化。
2. 用实际 ID 替换示例中的 `85` 和 `92`，运行 `.build/debug/mac-bt-audio run --device 85 --device 92`。启动后会显示 PID、设备明细和自动延迟表。
3. 播放音乐或节拍音。输入 `volume 85 50`、`mute 85`、`unmute 85`，确认只影响选中设备。用 `status` 查看自动基线，从当前值开始按 1–5 ms 微调。例如基线为 143 ms 时，可尝试 `delay 85 145`，再用 `delay 85 auto` 恢复自动值。将两路设备放在相近的位置听节拍，并观察欠载、溢出和重同步计数。
4. 输入 `quit` 或按 Ctrl-C，确认结束后仍在播放的系统音频立即回到 macOS 原有输出路径。也可向启动时显示的 PID 发送 SIGTERM 验证退出清理。

`delay <ID> <0-300>` 直接设置相对于该路硬件输出的额外延迟，步进为 1 ms。自动模式以设备、主声道流、安全偏移和一个缓冲周期的上报总时延计算差值，最慢设备设为 0 ms，超过 300 ms 时截断并提示。单路排障可使用 `run --device <ID|UID> --allow-single`。输入 `help` 可查看全部交互命令。

## 原型范围

- Swift 控制层负责设备枚举、会话生命周期和交互。C 层运行 IOProc、无锁 SPSC、线性插值 ASRC、交叉淡化延迟线和音量斜坡。以 CoreAudio 时间戳建立共同起点，并用采集与输出时钟估计及水位小幅调整重采样比。
- 自动对齐以 CoreAudio 上报为基准。蓝牙设备内部的编解码和缓冲时延可能变化，双蓝牙的听感及长期漂移仍需实机验证。
- 运行需要原生 Float32 PCM 虚拟流。设备断开或所选设备／采集格式变化时，会话停止并释放采集。重新运行 `list` 后可启动新会话。
- 单路出现欠载或溢出时会淡出、重新预填充并淡入，`status` 会累计重同步次数。重同步后可重新校对两路听感。
