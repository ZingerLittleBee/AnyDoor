import Foundation
import PluginInterface
import Testing
@testable import AnyDoor

@MainActor
struct PanelHotkeySectionTests {
    private func entry(_ item: BuiltinItem, hotkey: HotkeyDescriptor? = nil) -> PanelEntry {
        makeEntry(id: PanelEntry.id(for: .builtin(item)), source: .builtin(item), hotkey: hotkey, kind: item.kind)
    }

    private func app(_ name: String) -> PanelEntry {
        makeEntry(id: "app:\(name)", source: .appShortcut(UUID()), title: name, kind: .submenu)
    }

    private func makeEntry(
        id: String,
        source: PanelEntry.Source,
        hotkey: HotkeyDescriptor? = nil,
        title: String = "",
        kind: BuiltinItem.Kind
    ) -> PanelEntry {
        PanelEntry(
            id: id,
            source: source,
            displayOrder: 100,
            isVisible: true,
            hotkey: hotkey,
            title: title,
            subtitle: nil,
            symbol: "app.fill",
            kind: kind,
            toggleState: nil,
            permission: .notRequired
        )
    }

    private func sampleSections() -> [PanelHotkeySection] {
        PanelHotkeySection.sections(
            topLevel: [
                entry(.appShortcuts), entry(.portManager), entry(.cpuControl), entry(.brightness),
                entry(.windowLayout), entry(.muteAudio),
                entry(.darkMode, hotkey: HotkeyDescriptor(keyCode: 105, modifierFlags: 0)),
            ],
            apps: [app("Codex")],
            brightness: [entry(.brightnessUp), entry(.brightnessDown)],
            windows: [entry(.windowLeftHalf), entry(.windowTopLeftQuarter)]
        )
    }

    private func items(_ sections: [PanelHotkeySection]) -> [[BuiltinItem]] {
        sections.map { $0.entries.compactMap(\.builtinItem) }
    }

    @Test func listsEveryCommandThatTakesAHotkeyInPanelSectionOrder() {
        let sections = sampleSections()
        #expect(sections.map(\.kind) == [
            .apps, .panel(.quickToggles), .panel(.brightness), .panel(.tools), .windows,
        ])
        #expect(items(sections) == [
            [], [.muteAudio, .darkMode], [.brightnessUp, .brightnessDown], [.cpuControl],
            [.windowLeftHalf, .windowTopLeftQuarter],
        ])
    }

    @Test func omitsAppAndWindowSectionsWithoutTheirParents() {
        let sections = PanelHotkeySection.sections(
            topLevel: [entry(.darkMode)],
            apps: [app("Codex")],
            brightness: [entry(.brightnessUp)],
            windows: [entry(.windowLeftHalf)]
        )
        #expect(sections.map(\.kind) == [.panel(.quickToggles)])
    }

    @Test func assignedOnlyKeepsCommandsWithAHotkey() {
        let filtered = sampleSections().filtered(query: "", assignedOnly: true, hyperFlags: 0)
        #expect(items(filtered) == [[.darkMode]])
    }

    @Test func queryMatchesCommandAndSectionTitles() {
        let byCommand = sampleSections().filtered(query: L(.builtinDarkMode), assignedOnly: false, hyperFlags: 0)
        #expect(items(byCommand) == [[.darkMode]])

        let bySection = sampleSections().filtered(query: L(.builtinWindowLayout), assignedOnly: false, hyperFlags: 0)
        #expect(items(bySection) == [[.windowLeftHalf, .windowTopLeftQuarter]])
    }
}
