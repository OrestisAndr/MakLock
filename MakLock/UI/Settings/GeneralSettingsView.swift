import SwiftUI
import ServiceManagement

/// General settings tab: launch at login, idle auto-lock, sleep auto-lock.
struct GeneralSettingsView: View {
    @State private var settings = Defaults.shared.appSettings
    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    private let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"

    var body: some View {
        Form {
            Section {
                Toggle("Launch MakLock at login", isOn: $settings.launchAtLogin)
                    .toggleStyle(.goldSwitch)

                Toggle("Lock apps when Mac sleeps", isOn: $settings.lockOnSleep)
                    .toggleStyle(.goldSwitch)
            }

            Section {
                Toggle("Lock apps after idle timeout", isOn: $settings.lockOnIdle)
                    .toggleStyle(.goldSwitch)

                if settings.lockOnIdle {
                    HStack {
                        Text("Timeout:")
                        Slider(
                            value: Binding(
                                get: { Double(settings.idleTimeoutMinutes) },
                                set: { newValue in
                                    let minutes = Int(newValue)
                                    settings.idleTimeoutMinutes = minutes
                                    Defaults.shared.updateAppSettings { $0.idleTimeoutMinutes = minutes }
                                    if settings.lockOnIdle {
                                        IdleMonitorService.shared.startMonitoring()
                                    }
                                }
                            ),
                            in: 1...30,
                            step: 1
                        )
                        Text("\(settings.idleTimeoutMinutes) min")
                            .frame(width: 50, alignment: .trailing)
                            .monospacedDigit()
                    }
                }
            }

            Section {
                HStack {
                    Text("Auto-close timeout:")
                    Slider(
                        value: Binding(
                            get: { Double(settings.inactiveCloseMinutes) },
                            set: { newValue in
                                let minutes = Int(newValue)
                                settings.inactiveCloseMinutes = minutes
                                Defaults.shared.updateAppSettings { $0.inactiveCloseMinutes = minutes }
                            }
                        ),
                        in: 1...60,
                        step: 1
                    )
                    Text("\(settings.inactiveCloseMinutes) min")
                        .frame(width: 50, alignment: .trailing)
                        .monospacedDigit()
                }

                Text("Apps with the timer icon enabled will quit after this period of inactivity.")
                    .font(MakLockTypography.caption)
                    .foregroundColor(MakLockColors.textSecondary)
            }

            Section {
                Button("Check for Updates…") {
                    UpdateService.shared.updater.checkForUpdates()
                }

                HStack(spacing: 8) {
                    Text("MakLock \(version) (\(build))  ·  Made by MakMak")
                        .foregroundColor(MakLockColors.textSecondary)
                    Link(destination: URL(string: "https://github.com/dutkiewiczmaciej/MakLock")!) {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.right.square")
                            Text("GitHub")
                        }
                        .foregroundColor(MakLockColors.gold)
                    }
                }
                .font(MakLockTypography.caption)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear {
            settings = Defaults.shared.appSettings
        }
        .onChange(of: settings.launchAtLogin) { _ in save() }
        .onChange(of: settings.lockOnSleep) { _ in save() }
        .onChange(of: settings.lockOnIdle) { _ in save() }
    }

    private func save() {
        // Write only the fields this tab owns, never the whole (possibly stale) copy.
        Defaults.shared.updateAppSettings {
            $0.launchAtLogin = settings.launchAtLogin
            $0.lockOnSleep = settings.lockOnSleep
            $0.lockOnIdle = settings.lockOnIdle
        }

        // Start or stop idle monitoring based on toggle
        if settings.lockOnIdle {
            IdleMonitorService.shared.startMonitoring()
        } else {
            IdleMonitorService.shared.stopMonitoring()
        }

        // Auto-close service is always running if any app has autoClose enabled
        // (started in AppDelegate, timeout changes take effect on next timer)

        // Register or unregister launch at login
        updateLaunchAtLogin(enabled: settings.launchAtLogin)
    }

    private func updateLaunchAtLogin(enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("[MakLock] Failed to update login item: %@", error.localizedDescription)
        }
    }
}
