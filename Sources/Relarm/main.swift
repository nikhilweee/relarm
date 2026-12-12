import AppKit
import UserNotifications
import RelarmCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private enum NotificationAction {
        static let category = "RELARM_ALARM"
        static let stop = "RELARM_STOP"
        static let missed = "RELARM_MISSED"
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var alarms: [AlarmConfiguration] = []
    private var timers: [UUID: Timer] = [:]
    // One alarm rings at a time: a new one takes over from whatever is ringing.
    private var ringing: (id: UUID, sound: NSSound, notificationID: String)?
    private var ringTimeout: Timer?
    private var listWindow: AlarmListWindowController?
    private let updater = Updater()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.delegate = self
        registerNotificationActions(on: notificationCenter)
        updateStatusIcon()
        // A menu on the status item opens on either button; the delegate refills
        // it each time so the alarm list is current.
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        // Installed up front; only displayed while the app is a regular app.
        NSApp.mainMenu = makeMainMenu()
        restoreAlarms()
        updater.startAutomaticChecks()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopRinging()
    }

    // Reopening the app (Finder, `open`, Launchpad) brings the alarms window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showAlarmsWindow()
        return true
    }

    private func restoreAlarms() {
        alarms = Prefs.alarms
        for index in alarms.indices where alarms[index].isEnabled {
            alarms[index].nextFireDate = AlarmSchedule.nextFutureDate(
                after: alarms[index].nextFireDate, interval: alarms[index].interval
            )
        }
        sortAlarms()
        saveAndSchedule()
        // Alarms saved by an earlier install never asked for permission here.
        if alarms.contains(where: \.isEnabled) { requestNotificationsIfNeeded() }
    }

    @objc private func editFromMenu(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, let id = UUID(uuidString: text),
              let alarm = alarms.first(where: { $0.id == id }) else { return }
        presentForm(existing: alarm)
    }

    // Relarm lives in the status bar, but a visible window deserves a real menu
    // bar and Dock presence: become a regular app until that window closes.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Relarm", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(Updater.checkForUpdates), keyEquivalent: "").target = updater
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Relarm", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Relarm", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editMenu = NSMenu(title: "Edit")
        // undo:/redo: have no typed counterpart; the rest resolve on the field editor.
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")

        for submenu in [appMenu, editMenu, windowMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        NSApp.windowsMenu = windowMenu
        return main
    }

    private func showAlarmsWindow() {
        NSApp.setActivationPolicy(.regular)
        if listWindow == nil {
            let controller = AlarmListWindowController()
            controller.onAdd = { [weak self] in self?.addAlarm() }
            controller.onEdit = { [weak self] id in
                guard let self, let alarm = self.alarms.first(where: { $0.id == id }) else { return }
                self.presentForm(existing: alarm)
            }
            controller.onDuplicate = { [weak self] id in self?.duplicateAlarm(id: id) }
            controller.onToggle = { [weak self] id, enabled in self?.setEnabled(id: id, enabled: enabled) }
            controller.onDelete = { [weak self] id in self?.deleteAlarm(id: id) }
            controller.onClose = { NSApp.setActivationPolicy(.accessory) }
            listWindow = controller
        }
        listWindow?.refresh(alarms)
        activateApp()
        listWindow?.show()
    }

    private func addItem(to menu: NSMenu, title: String, action: Selector, key: String = "", represents: Any? = nil) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.representedObject = represents
        menu.addItem(item)
    }

    @objc private func addAlarm() { presentForm(existing: nil) }

    @objc private func openAlarms() { showAlarmsWindow() }

    @objc private func openSettings() {
        showAlarmsWindow()
        listWindow?.presentSettings()
    }

    private func presentForm(existing: AlarmConfiguration?) {
        showAlarmsWindow()
        listWindow?.presentAlarmForm(existing: existing) { [weak self] formResult in
            guard let self, let formResult else { return }
            if case .delete = formResult, let existing {
                self.deleteAlarm(id: existing.id)
                return
            }
            guard case let .saved(selection) = formResult else { return }
            self.saveAlarm(selection: selection, existing: existing)
        }
    }

    private func saveAlarm(selection: AlarmFormController.Selection, existing: AlarmConfiguration?) {
        let alarm = AlarmConfiguration(
            id: existing?.id ?? UUID(), name: selection.name,
            isEnabled: existing?.isEnabled ?? true,
            soundName: selection.soundName,
            secondsSinceMidnight: selection.secondsSinceMidnight, interval: selection.interval,
            nextFireDate: AlarmSchedule.initialFireDate(secondsSinceMidnight: selection.secondsSinceMidnight),
            ringDuration: selection.ringDuration
        )
        if let index = alarms.firstIndex(where: { $0.id == alarm.id }) {
            alarms[index] = alarm
        } else {
            alarms.append(alarm)
        }
        saveAndSchedule()
        requestNotificationsIfNeeded()
    }

    private func setEnabled(id: UUID, enabled: Bool) {
        guard let index = alarms.firstIndex(where: { $0.id == id }) else { return }
        alarms[index].isEnabled = enabled
        if enabled {
            alarms[index].nextFireDate = AlarmSchedule.nextFutureDate(
                after: alarms[index].nextFireDate, interval: alarms[index].interval
            )
        }
        if !enabled { stopAlarmSound(for: id) }
        saveAndSchedule()
    }

    // The copy keeps the original's schedule and on/off state, under a new id.
    private func duplicateAlarm(id: UUID) {
        guard var copy = alarms.first(where: { $0.id == id }) else { return }
        copy.id = UUID()
        copy.name += " copy"
        alarms.append(copy)
        saveAndSchedule()
    }

    private func deleteAlarm(id: UUID) {
        stopAlarmSound(for: id)
        alarms.removeAll { $0.id == id }
        saveAndSchedule()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func saveAndSchedule() {
        sortAlarms()
        Prefs.alarms = alarms
        timers.values.forEach { $0.invalidate() }
        timers.removeAll()
        for alarm in alarms where alarm.isEnabled {
            schedule(alarm)
        }
        updateStatusIcon()
        listWindow?.refresh(alarms)
    }

    // The badge dot means "something is scheduled", so it tracks enabled alarms.
    private func updateStatusIcon() {
        let symbol = alarms.contains(where: \.isEnabled) ? "bell.badge.fill" : "bell.fill"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Relarm")
    }

    private func sortAlarms() {
        alarms.sort {
            if $0.isEnabled != $1.isEnabled { return $0.isEnabled }
            return $0.nextFireDate < $1.nextFireDate
        }
    }

    private func schedule(_ alarm: AlarmConfiguration) {
        let timer = Timer(fireAt: alarm.nextFireDate, interval: 0,
                          target: self, selector: #selector(alarmFired(_:)), userInfo: alarm.id.uuidString, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        timers[alarm.id] = timer
    }

    @objc private func alarmFired(_ timer: Timer) {
        guard let text = timer.userInfo as? String, let id = UUID(uuidString: text),
              let index = alarms.firstIndex(where: { $0.id == id }), alarms[index].isEnabled else { return }
        timers[id] = nil
        let firingAlarm = alarms[index]
        alarms[index].nextFireDate = AlarmSchedule.nextFutureDate(
            after: alarms[index].nextFireDate.addingTimeInterval(Double(alarms[index].interval)),
            interval: alarms[index].interval
        )
        saveAndSchedule()
        deliverAlarm(for: firingAlarm, nextAlarm: alarms.first(where: \.isEnabled))
    }

    private func deliverAlarm(for alarm: AlarmConfiguration, nextAlarm: AlarmConfiguration?) {
        let center = UNUserNotificationCenter.current()
        let notificationID = "relarm.ring.\(UUID().uuidString)"
        center.getNotificationSettings { [weak self] settings in
            let canNotify = [.authorized, .provisional].contains(settings.authorizationStatus)
            // The sound needs no permission. It loops only when a notification offers Stop.
            DispatchQueue.main.async {
                self?.playAlarmSound(for: alarm, loops: canNotify, notificationID: notificationID)
            }
            guard canNotify else { return }
            let content = UNMutableNotificationContent()
            content.title = alarm.name
            // The scheduled time, so a timer that fires a few ms late still reads ":00".
            let now = clockLabel(alarm.nextFireDate)
            if let nextAlarm {
                content.body = "\(now). Next: \(clockLabel(nextAlarm.nextFireDate))"
            } else {
                content.body = "\(now). No upcoming alarms."
            }
            content.categoryIdentifier = NotificationAction.category
            content.userInfo = ["alarmID": alarm.id.uuidString]
            let request = UNNotificationRequest(identifier: notificationID, content: content, trigger: nil)
            center.add(request)
        }
    }

    private func registerNotificationActions(on center: UNUserNotificationCenter) {
        // A single action shows as a button; two or more collapse into an Options menu.
        let stop = UNNotificationAction(identifier: NotificationAction.stop, title: "Stop", options: [])
        // Without customDismissAction, macOS never reports the ✕, so the sound kept ringing.
        let category = UNNotificationCategory(identifier: NotificationAction.category, actions: [stop],
                                              intentIdentifiers: [], options: [.customDismissAction])
        center.setNotificationCategories([category])
    }

    private func playAlarmSound(for alarm: AlarmConfiguration, loops: Bool, notificationID: String) {
        stopRinging()
        guard let sound = NSSound(named: NSSound.Name(alarm.soundName)) else { return }
        sound.loops = loops
        sound.play()
        ringing = (alarm.id, sound, notificationID)
        // An unattended loop stops after the alarm's ring duration, and takes its notification with it.
        guard loops, alarm.ringDuration > 0 else { return }
        let timer = Timer(timeInterval: TimeInterval(alarm.ringDuration), repeats: false) { [weak self] _ in
            self?.stopRinging()
            self?.postMissedNotice(for: alarm)
        }
        RunLoop.main.add(timer, forMode: .common)
        ringTimeout = timer
    }

    // A record in Notification Center of an alarm nobody stopped, since its alert is gone.
    private func postMissedNotice(for alarm: AlarmConfiguration) {
        let content = UNMutableNotificationContent()
        content.title = "Missed: \(alarm.name) (\(clockLabel(alarm.nextFireDate)))"
        content.categoryIdentifier = NotificationAction.missed
        // Passive skips the on-screen alert and the sound, so the notice only waits in the list.
        content.interruptionLevel = .passive
        let request = UNNotificationRequest(identifier: "relarm.missed.\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // Deleting or turning off an alarm silences it only if it is the one ringing.
    private func stopAlarmSound(for id: UUID) {
        if ringing?.id == id { stopRinging() }
    }

    private func stopRinging() {
        ringTimeout?.invalidate()
        ringTimeout = nil
        ringing?.sound.stop()
        // Alerts stay on screen until dismissed, so one left behind would claim the alarm still rings.
        if let id = ringing?.notificationID {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        }
        ringing = nil
    }

    private func requestNotificationsIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            let showDenied = {
                DispatchQueue.main.async { self?.showError("Enable notifications in System Settings to receive Relarm alerts.") }
            }
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    // A fresh grant always starts as Temporary, so the style needs no second look.
                    granted ? self?.suggestPersistentAlertsIfNeeded() : showDenied()
                }
            case .denied:
                showDenied()
            default:
                if settings.alertStyle == .banner { self?.suggestPersistentAlertsIfNeeded() }
            }
        }
    }

    // macOS defaults every app to Temporary banners, and ignores Info.plist hints
    // for apps without a Developer ID, so the user has to pick Persistent. Ask once.
    private func suggestPersistentAlertsIfNeeded() {
        DispatchQueue.main.async {
            guard !Prefs.persistentAlertsTipShown else { return }
            Prefs.persistentAlertsTipShown = true
            let alert = NSAlert()
            alert.messageText = "Keep alarms on screen"
            alert.informativeText = "Relarm's notifications are set to Temporary, so they hide after a few seconds. "
                + "Choose Persistent to keep a ringing alarm on screen."
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Not Now")
            activateApp()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            openNotificationSettings()
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Relarm"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        activateApp()
        alert.runModal()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let enabled = alarms.filter(\.isEnabled)
        // Items without an action would otherwise be auto-disabled, and dimmed.
        menu.addItem(NSMenuItem(title: "Next Up", action: nil, keyEquivalent: ""))
        if enabled.isEmpty {
            menu.addItem(NSMenuItem(title: "No upcoming alarms", action: nil, keyEquivalent: ""))
        } else {
            for alarm in enabled {
                addItem(to: menu, title: "\(clockLabel(alarm.nextFireDate)): \(alarm.name)",
                        action: #selector(editFromMenu(_:)), represents: alarm.id.uuidString)
            }
        }
        menu.addItem(.separator())
        addItem(to: menu, title: "Open Alarms", action: #selector(openAlarms))
        addItem(to: menu, title: "Quit Relarm", action: #selector(quit), key: "q")
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let missed = notification.request.content.categoryIdentifier == NotificationAction.missed
        completionHandler(missed ? [.list] : [.banner])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        guard response.notification.request.content.categoryIdentifier == NotificationAction.category else {
            completionHandler()
            return
        }
        // Stop, a click on the notification, and its ✕ all mean the user is at the
        // Mac. Only one alarm rings at a time, so any of them silences it, even on
        // the notification of an alarm that a newer one took over from.
        DispatchQueue.main.async { [weak self] in
            self?.stopRinging()
            completionHandler()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
