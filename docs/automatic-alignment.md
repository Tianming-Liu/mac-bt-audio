# 自动对齐诊断（2026-12-13）

## 已确认的原因和时间轴

旧版本的 Auto 本身方向正确：对每路计算 max(设备 + 主声道流 + 安全偏移 + 缓冲周期) − 本路总时延，先到的一路增加延迟，最慢一路为 0。BuiltInSpeakerDevice 与其他 UID 使用同一条 C 输出路径，没有单独绕过延迟线。

确定的缺陷是手动值替换自动值：Session.Route.delay 原来返回 manualDelay ?? baseline.milliseconds。检查本机已保存偏好时，BuiltInSpeakerDevice 的手动延迟确实为 0，因此该设置会取消内置扬声器的自动补偿。现在手动 0 保留自动补偿，手动 1–500 ms 在自动值上叠加；Auto 清除微调。已有偏好不被改写，旧手动数值按额外微调解释。

Process Tap 把同一份采集帧写给所有路由，并以输入时间戳建立共同起点。输出 IOProc 的 out_time 是向硬件交付第一帧的时间，不是声学到达时间。每路起点为共同缓冲余量 + 本路(安全偏移 + 一个输出缓冲周期)；之后再经过设备和流的下游时延以及软件延迟线。因此：到达时间 = 共同输入起点 + 共同缓冲余量 + 本路上报总时延 + 自动补偿 + 手动微调。各输出回调的调用先后不应直接转化成声学时间差；环形缓冲目标水位和重采样 PI 控制保持起点后的速率稳定。

蓝牙的设备/流属性可能包括传输和编解码缓冲，但无法保证覆盖耳机内部全部动态缓存。物理耳机通常晚于内置扬声器，实际顺序仍以当前设备上报和声学测量为准，不能只根据设备类型硬编码。若用户早先处于纯 Auto，已保存手动 0 的缺陷不能解释那次现象，仍需连上耳机进一步确认驱动上报值和残差。

## 本机实测与可重复验证

本次 CoreAudio 枚举仅发现：
- BuiltInSpeakerDevice，48,000 Hz；设备 60 帧、流 690 帧、安全偏移 48 帧、缓冲 512 帧；总计 27.2917 ms，其中硬件/流 15.625 ms，调度 11.6667 ms。
- HDMI F24G30Q Pro，48,000 Hz；设备 88 帧、流 0 帧、安全偏移 576 帧、缓冲 512 帧；总计 24.5000 ms。

仅对这两台当前在线设备，内置扬声器本身较晚，自动值为 0 ms，HDMI 自动值为 3 ms（四舍五入，模型残差约 0.2083 ms）。没有连接蓝牙耳机，因此没有耳机实际自动补偿数值、声学延迟测量或听感验收结果。

AlignmentTests 使用实测内置参数和明确标为模拟的蓝牙参数（48 kHz，设备 9600 帧、缓冲 1024 帧，总 221.3333 ms），逐个执行真实 C 采集/输出 IOProc，输出回调有不同相位和块大小。结果：内置自动补偿 194 ms，蓝牙 0 ms；共同缓冲余量 64 ms；分别叠加 0、37、500 ms 微调，到达差与相应微调的误差均小于 1 ms，运行中无欠载、溢出或重同步，环形缓冲目标差小于一个蓝牙块。独立脉冲测试覆盖 1000 ms 总延迟和截断边界，确保自动 500 + 手动 500 不被旧 500 ms 延迟线截断。菜单模型测试也验证手动 0、120 和 500 均保留自动值。

自动值仍最多 500 ms；上报差值超过它时 CLI 会提示截断。手动滑块仍为每路 0–500 ms：自动对齐后，任一方向小于等于 500 ms 的固定两路残差可通过继续延迟较早的一路补偿。量化带来的相对残差小于约 1 ms；实际耳机未连接，驱动未上报的缓存、无线波动和声传播差尚未测量，不能给实际声学残差一个可信数值上界，也不能承诺滑块覆盖全部实际情况。

## 验证与交付

swift test：Core 28 个测试与 App 20 个测试全部通过，包括参数化时间轴、脉冲、持久化控制和长期漂移测试。
swift build 与 swift build -c release：成功，零警告。
已通过 AppKit 正常退出正在运行的 dist 应用（原 PID 11490），并以显式 SIGN_IDENTITY 执行 ./scripts/build-app.sh 完成重新打包。plutil -lint 通过；沙箱外 codesign --verify --deep --strict 退出码为 0；codesign -dv 确认 Authority=Apple Development: Tianming Liu (6AB3WPYT6S)，证书链至 Apple Root CA；codesign -d -r - 的 designated requirement 仍绑定 certificate leaf[subject.CN]，不是 cdhash。沙箱内独立校验曾因无法读取信任链返回 CSSMERR_TP_NOT_TRUSTED，沙箱外校验正常。不重置 TCC，不改变签名策略，不恢复已停止的其他排查。

时间戳和属性语义依据本机 Apple SDK 的 AudioHardware.h 中 AudioDeviceIOProc 注释、AudioHardwareBase.h 中 kAudioDevicePropertyLatency 和 kAudioDevicePropertySafetyOffset 注释。
