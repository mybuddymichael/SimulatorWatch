import ServiceManagement
import SwiftUI

struct Simulator: Identifiable, Sendable {
	let id: String  // UDID
	let name: String
	let os: String
	let bootedAt: Date?
}

/// Runs a command without blocking a thread. Returns its output, or nil when it fails, exits non-zero,
/// or runs longer than `timeout`, in which case it is killed.
enum Command {
	private final class State: @unchecked Sendable {
		let lock = NSLock()
		var output = Data()
		var eof = false
		var exitStatus: Int32?
		var continuation: CheckedContinuation<Data?, Never>?

		/// Applies `change` under the lock, then resumes once output is complete and the process has exited.
		func update(_ change: (State) -> Void) {
			lock.lock()
			defer { lock.unlock() }
			change(self)
			if eof, let exitStatus { resume(exitStatus == 0 ? output : nil) }
		}

		func resume(_ result: Data?) {
			continuation?.resume(returning: result)
			continuation = nil
		}
	}

	static func run(_ path: String, _ args: [String], timeout: TimeInterval = 10) async -> Data? {
		let process = Process()
		process.executableURL = URL(fileURLWithPath: path)
		process.arguments = args
		process.standardInput = FileHandle.nullDevice
		process.standardError = FileHandle.nullDevice
		let pipe = Pipe()
		process.standardOutput = pipe
		let state = State()

		return await withCheckedContinuation { continuation in
			state.continuation = continuation
			pipe.fileHandleForReading.readabilityHandler = { handle in
				let chunk = handle.availableData
				if chunk.isEmpty { handle.readabilityHandler = nil }
				state.update {
					$0.output.append(chunk)
					if chunk.isEmpty { $0.eof = true }
				}
			}
			process.terminationHandler = { finished in
				state.update { $0.exitStatus = finished.terminationStatus }
			}
			do {
				try process.run()
			} catch {
				pipe.fileHandleForReading.readabilityHandler = nil
				state.update { $0.resume(nil) }
				return
			}
			DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
				state.update { $0.resume(nil) }
				guard process.isRunning else { return }
				process.terminate()
				DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
					if process.isRunning { kill(process.processIdentifier, SIGKILL) }
				}
			}
		}
	}
}

enum SimCtl {
	/// simctl inside the selected Xcode, or nil when Xcode is missing or xcode-select points to a bad path.
	/// Calling it directly skips xcrun, which shows the "install developer tools" dialog when Xcode is missing.
	static func locate() async -> String? {
		guard let data = await Command.run("/usr/bin/xcode-select", ["-p"], timeout: 5) else { return nil }
		let developerDir = String(decoding: data, as: UTF8.self)
			.trimmingCharacters(in: .whitespacesAndNewlines)
		let path = developerDir + "/usr/bin/simctl"
		return FileManager.default.isExecutableFile(atPath: path) ? path : nil
	}

	static func booted(_ simctl: String) async -> [Simulator]? {
		struct Device: Decodable {
			let udid: String
			let name: String
			let state: String
			let lastUsedAt: String?
		}
		struct Listing: Decodable { let devices: [String: [Device]] }

		guard let data = await Command.run(simctl, ["list", "devices", "booted", "-j"]),
			let listing = try? JSONDecoder().decode(Listing.self, from: data)
		else { return nil }

		let booted = listing.devices.flatMap { runtime, devices in
			devices.filter { $0.state == "Booted" }.map { (runtime, $0) }
		}
		if booted.isEmpty { return [] }

		let startTimes = await launchdSimStartTimes()
		let iso = ISO8601DateFormatter()
		return booted.map { runtime, device in
			Simulator(
				id: device.udid,
				name: device.name,
				os: osName(runtime),
				bootedAt: startTimes[device.udid] ?? device.lastUsedAt.flatMap(iso.date(from:))
			)
		}.sorted { $0.name < $1.name }
	}

	/// "com.apple.CoreSimulator.SimRuntime.iOS-27-0" -> "iOS 27.0"
	static func osName(_ runtime: String) -> String {
		let parts = (runtime.components(separatedBy: "SimRuntime.").last ?? runtime)
			.split(separator: "-")
		guard let platform = parts.first else { return runtime }
		return "\(platform) \(parts.dropFirst().joined(separator: "."))"
	}

	/// Each booted simulator runs a launchd_sim process whose arguments contain the device UDID.
	/// Its elapsed time is the time since boot.
	static func launchdSimStartTimes() async -> [String: Date] {
		guard let data = await Command.run("/bin/ps", ["-axo", "etime=,command="]) else { return [:] }
		var result: [String: Date] = [:]
		let now = Date()
		for line in String(decoding: data, as: UTF8.self).split(separator: "\n")
		where line.contains("launchd_sim ") {
			let fields = line.split(separator: " ", maxSplits: 1)
			guard fields.count == 2, let seconds = parseElapsed(String(fields[0])),
				let devices = fields[1].range(of: "/Devices/")
			else { continue }
			let udid = fields[1][devices.upperBound...].prefix(36)
			result[String(udid)] = now.addingTimeInterval(-seconds)
		}
		return result
	}

	/// ps etime format: [[dd-]hh:]mm:ss
	static func parseElapsed(_ value: String) -> TimeInterval? {
		var days = 0.0
		var clock = Substring(value)
		if let dash = value.firstIndex(of: "-") {
			days = Double(value[..<dash]) ?? 0
			clock = value[value.index(after: dash)...]
		}
		let numbers = clock.split(separator: ":").compactMap { Double($0) }
		guard !numbers.isEmpty else { return nil }
		return numbers.reduce(0) { $0 * 60 + $1 } + days * 86_400
	}
}

@MainActor @Observable
final class Model {
	var simulators: [Simulator] = []
	/// Why the list may be out of date, or nil when the last refresh succeeded.
	var problem: String?
	var busy = false
	var launchAtLogin = SMAppService.mainApp.status
	var now = Date()
	/// Polls every 10 s while the menu is open and every 3 min while it is closed.
	var menuOpen = false {
		didSet { if menuOpen != oldValue { startPolling() } }
	}

	private var simctl: String?
	private var failures = 0
	private var generation = 0
	private var refreshing = false
	private var pollTask: Task<Void, Never>?

	init() { startPolling() }

	private func startPolling() {
		pollTask?.cancel()
		pollTask = Task {
			while !Task.isCancelled {
				await refresh()
				// Back off after failures so a broken Xcode setup isn't retried every few seconds.
				let delay = min((menuOpen ? 10 : 180) * pow(2, Double(min(failures, 8))), 1800)
				try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay / 5))
			}
		}
	}

	/// Skips when a refresh is already running unless `force` is set. Only the newest refresh updates the list.
	func refresh(force: Bool = false) async {
		if refreshing && !force { return }
		generation += 1
		let mine = generation
		refreshing = true
		defer { if mine == generation { refreshing = false } }

		if simctl == nil { simctl = await SimCtl.locate() }
		let result = if let simctl { await SimCtl.booted(simctl) } else { nil as [Simulator]? }
		guard mine == generation else { return }

		now = Date()
		launchAtLogin = SMAppService.mainApp.status
		if let result {
			simulators = result
			problem = nil
			failures = 0
		} else {
			problem =
				simctl == nil
				? "Xcode not found. Select one with xcode-select."
				: "Couldn't read simulators. The list may be out of date."
			simctl = nil  // look up Xcode again next time
			failures += 1
		}
	}

	func shutDown(_ target: String) {
		guard let simctl else { return }
		busy = true
		Task {
			_ = await Command.run(simctl, ["shutdown", target], timeout: 30)
			busy = false
			await refresh(force: true)
		}
	}

	func setLaunchAtLogin(_ enabled: Bool) {
		do {
			if enabled {
				try SMAppService.mainApp.register()
			} else {
				try SMAppService.mainApp.unregister()
			}
		} catch {
			NSLog("SimulatorWatch launch at login: \(error)")
		}
		launchAtLogin = SMAppService.mainApp.status
		if launchAtLogin == .requiresApproval {
			SMAppService.openSystemSettingsLoginItems()
		}
	}
}

@main
struct SimulatorWatchApp: App {
	@State private var model = Model()

	var body: some Scene {
		MenuBarExtra {
			MenuContent(model: model)
		} label: {
			HStack(spacing: 2) {
				Image(systemName: "iphone")
				Text("\(model.simulators.count)\(model.problem == nil ? "" : "?")")
			}
		}
		.menuBarExtraStyle(.window)
	}
}

struct MenuContent: View {
	let model: Model

	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			VStack(alignment: .leading, spacing: 10) {
				Text(model.simulators.isEmpty ? "No simulators running" : "Running simulators")
					.font(.headline)

				ForEach(model.simulators) { sim in
					HStack {
						VStack(alignment: .leading, spacing: 2) {
							Text(sim.name)
							Text("\(sim.os) · \(uptime(sim))")
								.font(.caption)
								.foregroundStyle(.secondary)
						}
						Spacer()
						Button("Shut down") { model.shutDown(sim.id) }
					}
				}

				if model.simulators.count > 1 {
					Button("Shut down all") { model.shutDown("all") }
				}
			}
			.disabled(model.busy)

			if let problem = model.problem {
				Text(problem)
					.font(.caption)
					.foregroundStyle(.orange)
			}

			Divider()

			Toggle(
				"Launch at login",
				isOn: Binding(
					get: { model.launchAtLogin == .enabled },
					set: { model.setLaunchAtLogin($0) }
				)
			)
			if model.launchAtLogin == .requiresApproval {
				Text("Allow SimulatorWatch in System Settings › General › Login Items.")
					.font(.caption)
					.foregroundStyle(.secondary)
			}

			HStack {
				Button("Refresh") { Task { await model.refresh() } }
				Spacer()
				Button("Quit") { NSApplication.shared.terminate(nil) }
			}
		}
		.padding(12)
		.frame(width: 300)
		.onAppear { model.menuOpen = true }
		.onDisappear { model.menuOpen = false }
	}

	func uptime(_ sim: Simulator) -> String {
		guard let bootedAt = sim.bootedAt else { return "uptime unknown" }
		let seconds = max(0, Int(model.now.timeIntervalSince(bootedAt)))
		let hours = seconds / 3600
		let minutes = seconds % 3600 / 60
		if hours > 0 { return "up \(hours)h \(minutes)m" }
		return "up \(minutes)m"
	}
}
