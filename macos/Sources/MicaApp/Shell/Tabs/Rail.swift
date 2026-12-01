import AppKit
import SwiftUI
import WebKit
import MicaCore
import UniformTypeIdentifiers

/// Site icon of a tab in the collapsed sidebar; same interactions as a tab row.
struct RailTile: View {
    @ObservedObject var tab: Tab
    @ObservedObject var browser: BrowserModel
    @State private var hover = false
    var body: some View {
        let selected = browser.selectedID == tab.id
        Button { browser.select(tab) } label: {
            // Same plate as RailPlus, so the icons read as equal tiles; the monogram drops its own box inside it.
            TabIcon(tab: tab, size: 20, plain: true, tint: selected || hover ? Palette.ink : Palette.text2)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).fill(selected ? Palette.selected : hover ? Palette.pressed : Palette.hover).shadow(color: selected ? Palette.shadow : .clear, radius: 2, y: 1))
                .contentShape(Rectangle())
        }
        .overlay(alignment: .topTrailing) {
            if tab.pinned && !hover {
                Image(systemName: "pin").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Palette.ink)
                    .padding(2).background(RoundedRectangle(cornerRadius: 3).fill(Palette.raised))
                    .accessibilityHidden(true).transition(.opacity)
            }
        }
        .buttonStyle(PressStyle(scale: 0.92))
        .animation(Motion.hover, value: hover)
        .animation(Motion.hover, value: selected)
        .help(tab.title.isEmpty ? (tab.url?.host ?? browser.text("новая вкладка", "Новая вкладка")) : tab.title)
        .accessibilityLabel((tab.pinned ? browser.text("закреплена: ", "Закреплена: ") : "") + (tab.title.isEmpty ? browser.text("новая вкладка", "Новая вкладка") : tab.title))
        .accessibilityValue(tab.phase == .frozen ? browser.text("вкладка зафрижена", "Вкладка зафрижена") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        // After the tile's own label and tooltip, so the badge keeps "закрыть: …" instead of inheriting them.
        .modifier(TileCloseBadge(tab: tab, browser: browser, hover: $hover))
        .modifier(TabInteractions(tab: tab, browser: browser))
    }
}

struct RailPlus: View {
    @ObservedObject var browser: BrowserModel
    @State private var hover = false
    var body: some View {
        Button { _ = browser.add(); browser.focusAddress += 1 } label: {
            Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                .foregroundStyle(hover ? Palette.ink : Palette.text2)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).fill(hover ? Palette.pressed : Palette.hover))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 0.92))
        .onHover { hover = $0 }.animation(Motion.hover, value: hover)
        .help(browser.text("новая вкладка", "Новая вкладка") + " ⌘T")
        .accessibilityLabel(browser.text("новая вкладка", "Новая вкладка"))
    }
}
