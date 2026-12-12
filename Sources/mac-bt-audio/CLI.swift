import Darwin
import Dispatch
import Foundation
import MacBTAudioCore

private struct CommandError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private let usage = """
用法
  mac-bt-audio list
  mac-bt-audio run --device <ID|UID> --device <ID|UID> [--device <ID|UID> ...]
  mac-bt-audio run --device <ID|UID> --allow-single
"""

private let commands = """
交互命令
  volume <ID> <0-100>     设置单路音量
  mute <ID> / unmute <ID> 独立静音或恢复
  delay <ID> <0-\(DelayBaseline.maximumMilliseconds)>      设置单路额外延迟（ms）
  delay <ID> auto         恢复自动延迟
  status                  查看路由状态
  help                    显示命令
  quit                    停止并恢复系统原声（也可按 Ctrl-C）
"""

private func emit(_ message: String) {
    FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

private func writeError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private func decimal(_ value: Double, _ digits: Int = 2) -> String {
    String(format: "%.*f", digits, value)
}

private func showDevices(_ devices: [OutputDevice]) {
    emit("ID\t默认\t名称\t类型\tHz\t声道\t总延迟 ms\t设备 / 流 / 安全偏移 / 缓冲（帧/ms）\tUID")
    for device in devices {
        let latency = device.latency
        let breakdown = [latency.device, latency.stream, latency.safety, latency.buffer].map {
            "\($0)/\(decimal(latency.milliseconds($0)))"
        }.joined(separator: "  ")
        let name = device.name.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        emit("\(device.id)\t\(device.isDefault ? "*" : "-")\t\(name)\t\(device.transport)\t\(decimal(device.sampleRate, 0))\t\(device.channels)\t\(decimal(latency.totalMilliseconds))\t\(breakdown)\t\(device.uid)")
    }
    if devices.isEmpty { emit("未发现有输出声道的设备。") }
}

private func selectDevices(_ arguments: ArraySlice<String>) throws -> ([OutputDevice], Bool) {
    var items = arguments.makeIterator()
    var identifiers: [String] = []
    var allowSingle = false
    while let argument = items.next() {
        switch argument {
        case "--device":
            guard let value = items.next(), !value.isEmpty, !value.hasPrefix("--") else {
                throw CommandError("--device 需要设备 ID 或 UID")
            }
            identifiers.append(value)
        case "--allow-single":
            allowSingle = true
        default:
            throw CommandError("未知参数 \(argument)")
        }
    }
    guard identifiers.count >= (allowSingle ? 1 : 2) else {
        throw CommandError("至少需要两台输出设备，单路排障可加 --allow-single")
    }
    let available = try OutputDevice.enumerate()
    var seen: Set<UInt32> = []
    let devices = try identifiers.map { identifier in
        guard let device = available.first(where: { String($0.id) == identifier }) ??
            available.first(where: { !$0.uid.isEmpty && $0.uid == identifier }) else {
            throw CommandError("找不到输出设备 \(identifier)，请先运行 mac-bt-audio list")
        }
        guard seen.insert(device.id).inserted else { throw CommandError("输出设备 \(device.id) 重复") }
        return device
    }
    return (devices, allowSingle)
}

@MainActor
private final class Console {
    private let session = AudioSession()
    private var signals: [DispatchSourceSignal] = []
    private var input: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var pending: [UInt8] = []
    private var discardedLine = false

    func run(_ devices: [OutputDevice], allowSingle: Bool) throws -> Never {
        installSignals()
        emit("PID \(getpid())")
        showDevices(devices)
        try session.start(devices: devices, allowSingle: allowSingle) { [weak self] message in
            writeError(message)
            self?.finish(1)
        }
        emit("ID\t上报总延迟 ms\t自动额外延迟 ms")
        for status in session.statuses {
            emit("\(status.device.id)\t\(decimal(status.device.latency.totalMilliseconds))\t\(status.baseline.milliseconds)")
            if status.baseline.clipped {
                writeError("设备 \(status.device.id) 的自动延迟超过 \(DelayBaseline.maximumMilliseconds) ms，已限制为 \(DelayBaseline.maximumMilliseconds) ms，可能仍存在时间差。")
            }
        }
        emit(commands)
        installInput()
        installCaptureCheck()
        RunLoop.main.run()
        finish(0)
    }

    private func installSignals() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [self] in
                MainActor.assumeIsolated {
                    emit(number == SIGINT ? "收到 SIGINT，正在停止会话。" : "收到 SIGTERM，正在停止会话。")
                    finish(0)
                }
            }
            signals.append(source)
            source.resume()
        }
    }

    private func installInput() {
        let source = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readInput() } }
        input = source
        source.resume()
    }

    private func installCaptureCheck() {
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + .seconds(5))
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let capture = self.session.captureStatus else { return }
                if capture.audibleFrames == 0 {
                    let detail = capture.frames == 0 ? "尚未收到采集帧" : "采集帧全部为零"
                    writeError("\(detail)。请播放音乐或节拍音后运行 status。若仍无声，请检查\(capturePermissionHelp)")
                }
                self.timer?.cancel()
                self.timer = nil
            }
        }
        timer = source
        source.resume()
    }

    private func readInput() {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress!, $0.count) }
        if count == 0 {
            if !pending.isEmpty, !discardedLine { handle(String(decoding: pending, as: UTF8.self)) }
            finish(0)
        }
        if count < 0 {
            if errno == EINTR || errno == EAGAIN { return }
            writeError("读取终端输入失败（errno \(errno)）")
            finish(1)
        }
        for byte in bytes.prefix(count) {
            if byte == 10 {
                if !discardedLine { handle(String(decoding: pending, as: UTF8.self)) }
                pending.removeAll(keepingCapacity: true)
                discardedLine = false
            } else if pending.count < 4096 {
                pending.append(byte)
            } else if !discardedLine {
                writeError("命令超过 4096 字节，已忽略。")
                discardedLine = true
            }
        }
    }

    private func handle(_ line: String) {
        let parts = line.split(whereSeparator: \.isWhitespace)
        guard let command = parts.first else { return }
        do {
            switch (command, parts.count) {
            case ("help", 1): emit(commands)
            case ("quit", 1): finish(0)
            case ("status", 1): showStatus()
            case ("volume", 3):
                guard let value = Int(parts[2]) else { throw CommandError("音量应为 0–100 的整数") }
                try session.setVolume(value, device: parseID(parts[1]))
                emit("设备 \(parts[1]) 音量已设为 \(value)%")
            case ("mute", 2), ("unmute", 2):
                try session.setMuted(command == "mute", device: parseID(parts[1]))
                emit("设备 \(parts[1]) \(command == "mute" ? "已静音" : "已取消静音")")
            case ("delay", 3):
                let id = try parseID(parts[1])
                if parts[2] == "auto" {
                    try session.setDelay(nil, device: id)
                    let baseline = session.statuses.first { $0.device.id == id }?.baseline.milliseconds ?? 0
                    emit("设备 \(id) 已恢复自动延迟 \(baseline) ms")
                } else {
                    guard let value = Int(parts[2]) else { throw CommandError("延迟应为 0–\(DelayBaseline.maximumMilliseconds) 的整数或 auto") }
                    try session.setDelay(value, device: id)
                    emit("设备 \(id) 额外延迟已设为 \(value) ms")
                }
            default: throw CommandError("命令或参数无效，输入 help 查看用法")
            }
        } catch {
            writeError(error.localizedDescription)
        }
    }

    private func parseID(_ value: Substring) throws -> UInt32 {
        guard let id = UInt32(value) else { throw CommandError("设备 ID 应为 list 列出的数字短 ID") }
        return id
    }

    private func showStatus() {
        if let capture = session.captureStatus {
            let measured = capture.measuredSampleRate.map { decimal($0) + " Hz" } ?? "待采样"
            let cadence = capture.callbacksPerSecond.map { decimal($0) + " 次/秒" } ?? "待采样"
            emit("采集标称 \(decimal(capture.sampleRate, 0)) Hz，实测 \(measured)，回调 \(cadence)，累计 \(capture.frames) 帧，非零 \(capture.audibleFrames) 帧")
            showPCM("采集", formats: capture.formats, buffers: capture.buffers)
        }
        emit("ID\tHz\t基线 ms\t当前 ms\t模式\t音量\t帧率差 ppm\t校正 ppm\t水位帧/ms\t平滑/目标 ms\t欠载\t溢出\t重同步\t状态")
        let rows = session.statuses
        for row in rows {
            let volume = "\(row.volume)%\(row.muted ? "（静音）" : "")"
            emit("\(row.device.id)\t\(decimal(row.device.sampleRate, 0))\t\(row.baseline.milliseconds)\t\(row.delayMilliseconds)\t\(row.automatic ? "自动" : "手动")\t\(volume)\t\(row.driftPPM)\t\(row.correctionPPM)\t\(row.ringFrames)/\(decimal(row.ringMilliseconds))\t\(decimal(row.filteredRingMilliseconds))/\(decimal(row.targetRingMilliseconds))\t\(row.underruns)\t\(row.overflows)\t\(row.resyncs)\t\(row.running ? "运行" : "预填充")")
        }
        for row in rows {
            showPCM("设备 \(row.device.id)", formats: row.formats, buffers: row.buffers)
            emit("设备 \(row.device.id) output_callbacks=\(row.outputCallbacks) output_frames=\(row.outputFrames) output_audible_frames=\(row.outputAudibleFrames) peak=\(decimal(Double(row.peak), 6))（会话峰值）")
            let hardware = row.hardware
            let virtualVolume = hardware.virtualMainVolume.map { decimal(Double($0), 4) } ?? "不可用"
            let mainVolume = hardware.mainVolumeScalar.map { decimal(Double($0), 4) } ?? "不可用"
            let streams = hardware.streams.map { "\($0.id)=\(halFlag($0.active))" }.joined(separator: ", ")
            emit("设备 \(row.device.id) HAL Mute=\(halFlag(hardware.muted)) VirtualMainVolume=\(virtualVolume) MainVolumeScalar=\(mainVolume) DeviceIsRunningSomewhere=\(halFlag(hardware.runningSomewhere)) StreamIsActive=[\(streams)]")
        }
        let levels = rows.filter(\.running).map(\.filteredRingMilliseconds)
        if levels.count > 1, let min = levels.min(), let max = levels.max() {
            emit("运行路由间平滑水位差 \(decimal(max - min)) ms")
        }
    }

    private func halFlag(_ value: Bool?) -> String {
        value.map { $0 ? "1" : "0" } ?? "不可用"
    }

    private func showPCM(_ label: String, formats: [String], buffers: PCMBufferStatus) {
        for format in formats { emit("\(label) \(format)") }
        emit("\(label) ABL \(buffers.count) 缓冲区、\(buffers.frames) 帧、左右步幅 \(buffers.leftStride)/\(buffers.rightStride) 样本、无效回调 \(buffers.invalidCallbacks)")
    }

    private func finish(_ status: Int32) -> Never {
        let issues = session.stop()
        for issue in issues { writeError("清理异常：\(issue)") }
        signals.forEach { $0.cancel() }
        input?.cancel()
        timer?.cancel()
        if issues.isEmpty && status == 0 { emit("会话已停止，已释放系统音频采集。") }
        exit(issues.isEmpty ? status : 1)
    }
}

@main
private struct MacBTAudio {
    @MainActor static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        do {
            switch arguments.first {
            case nil, "--help", "-h", "help":
                emit(usage)
            case "list":
                guard arguments.count == 1 else { throw CommandError("list 无需附加参数") }
                showDevices(try OutputDevice.enumerate())
            case "run":
                let option = arguments.dropFirst().first
                if option == "--help" || option == "-h" {
                    emit(usage)
                    return
                }
                let (devices, allowSingle) = try selectDevices(arguments.dropFirst())
                try Console().run(devices, allowSingle: allowSingle)
            default:
                throw CommandError("未知子命令 \(arguments.first ?? "")\n\(usage)")
            }
        } catch {
            writeError(error.localizedDescription)
            exit(error is CommandError ? 2 : 1)
        }
    }
}
