import AppKit
import SwiftUI
import WebKit
import MicaCore
import UniformTypeIdentifiers

struct ErrorPage: View {
    @ObservedObject var tab: Tab
    @ObservedObject var browser: BrowserModel
    let error: String
    var body: some View {
        ZStack {
            Palette.canvas
            VStack(alignment: .leading, spacing: Space.normal) {
                Image(systemName: tab.phase == .terminated ? "arrow.triangle.2.circlepath" : tab.certificateFailure ? "lock.trianglebadge.exclamationmark" : "wifi.exclamationmark")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(Palette.text2)
                    .frame(width: 44, height: 44).background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.track))
                Text(tab.phase == .terminated ? browser.text("страница остановлена", "Страница остановлена") : tab.certificateFailure ? browser.text("сертификат сайта не прошёл проверку", "Сертификат сайта не прошёл проверку") : browser.text("страница недоступна", "Страница недоступна"))
                    .font(.system(size: 24, weight: .regular)).tracking(-0.4).foregroundStyle(Palette.ink).padding(.top, Space.small)
                if let host = tab.certificateWarning?.origin ?? tab.url?.host { Text(host).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text2).textSelection(.enabled) }
                Text(tab.certificateFailure
                     ? browser.text("подлинность сайта не подтверждена. пароли и другие данные могут быть перехвачены.", "Подлинность сайта не подтверждена. Пароли и другие данные могут быть перехвачены.")
                     : error).font(.system(size: 13)).foregroundStyle(Palette.text2).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if tab.certificateWarning != nil {
                    Text(browser.text("вы можете открыть сайт на свой риск.", "Вы можете открыть сайт на свой риск."))
                        .font(.system(size: 13)).foregroundStyle(Palette.text2)
                }
                HStack(spacing: Space.small) {
                    Button(tab.phase == .terminated ? browser.text("восстановить", "Восстановить") : browser.text("повторить", "Повторить")) { tab.reload() }.buttonStyle(MButtonStyle(kind: .primary))
                    Button(browser.text("назад", "Назад")) { tab.error = nil; tab.webView?.goBack() }.buttonStyle(MButtonStyle(kind: .secondary)).disabled(!tab.canBack)
                }
                .padding(.top, Space.small)
                if tab.certificateWarning != nil {
                    Button(browser.text("перейти на свой риск…", "Перейти на свой риск…")) { tab.confirmCertificateException() }
                        .buttonStyle(MButtonStyle(kind: .secondary))
                }
            }
            .frame(maxWidth: 480, alignment: .leading)
            .padding(40)
        }
    }
}
