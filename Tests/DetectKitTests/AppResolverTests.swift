import XCTest
@testable import DetectKit

final class AppResolverTests: XCTestCase {
    private func app(_ bundle: String, pid: pid_t, name: String, ordinary: Bool = true) -> VisibleApp {
        VisibleApp(pid: pid, bundleID: bundle, name: name, ordinary: ordinary)
    }

    func testChromeHelperCollapsesByPrefix() {
        let apps = [
            app("com.google.Chrome", pid: 10, name: "Google Chrome"),
            app("com.google.Chrome.helper", pid: 55, name: "Google Chrome Helper", ordinary: false),
        ]
        let resolved = AppResolver.resolve(
            pid: 55,
            processBundleID: "com.google.Chrome.helper",
            apps: apps,
            parentPID: { _ in 1 }
        )
        XCTAssertEqual(resolved.pid, 10)
        XCTAssertEqual(resolved.bundleID, "com.google.Chrome")
        XCTAssertEqual(resolved.name, "Google Chrome")
    }

    func testPrefixDoesNotCrossBundleBoundary() {
        let apps = [
            app("com.google.Chrome", pid: 10, name: "Google Chrome"),
            app("com.google.ChromeCanary", pid: 20, name: "Chrome Canary"),
        ]
        let resolved = AppResolver.resolve(
            pid: 77,
            processBundleID: "com.google.ChromeCanary.helper",
            apps: apps,
            parentPID: { _ in 1 }
        )
        XCTAssertEqual(resolved.pid, 20)
        XCTAssertEqual(resolved.bundleID, "com.google.ChromeCanary")
    }

    func testSafariWebContentUsesParentChain() {
        let apps = [
            app("com.apple.Safari", pid: 30, name: "Safari"),
            app("com.apple.WebKit.WebContent", pid: 90, name: "Safari Web Content", ordinary: false),
        ]
        let resolved = AppResolver.resolve(
            pid: 90,
            processBundleID: "com.apple.WebKit.WebContent",
            apps: apps,
            parentPID: { pid in pid == 90 ? 30 : 1 }
        )
        XCTAssertEqual(resolved.pid, 30)
        XCTAssertEqual(resolved.bundleID, "com.apple.Safari")
        XCTAssertEqual(resolved.name, "Safari")
    }

    func testFirefoxContentProcessUsesSameBundlePrefix() {
        let apps = [
            app("org.mozilla.firefox", pid: 40, name: "Firefox"),
            app("org.mozilla.plugincontainer", pid: 41, name: "plugin-container", ordinary: false),
        ]
        let resolved = AppResolver.resolve(
            pid: 41,
            processBundleID: "org.mozilla.firefox",
            apps: apps,
            parentPID: { _ in 1 }
        )
        XCTAssertEqual(resolved.pid, 40)
        XCTAssertEqual(resolved.bundleID, "org.mozilla.firefox")
        XCTAssertEqual(resolved.name, "Firefox")
    }

    func testYandexAndArcHelpers() {
        let apps = [
            app("ru.yandex.desktop.yandex-browser", pid: 60, name: "Яндекс Браузер"),
            app("company.thebrowser.Browser", pid: 70, name: "Arc"),
        ]
        let yandex = AppResolver.resolve(
            pid: 61,
            processBundleID: "ru.yandex.desktop.yandex-browser.helper",
            apps: apps,
            parentPID: { _ in 1 }
        )
        XCTAssertEqual(yandex.pid, 60)
        XCTAssertEqual(yandex.name, "Яндекс Браузер")

        let arc = AppResolver.resolve(
            pid: 71,
            processBundleID: "company.thebrowser.Browser.helper",
            apps: apps,
            parentPID: { _ in 1 }
        )
        XCTAssertEqual(arc.pid, 70)
        XCTAssertEqual(arc.bundleID, "company.thebrowser.Browser")
    }

    func testOrdinaryAppStaysItself() {
        let apps = [app("us.zoom.xos", pid: 15, name: "zoom.us")]
        let resolved = AppResolver.resolve(
            pid: 15,
            processBundleID: "us.zoom.xos",
            apps: apps,
            parentPID: { _ in 1 }
        )
        XCTAssertEqual(resolved.pid, 15)
        XCTAssertEqual(resolved.bundleID, "us.zoom.xos")
        XCTAssertEqual(resolved.name, "zoom.us")
    }

    func testArcLowercaseHALBundleStillResolvesWithoutParentAccess() {
        let apps = [app("company.thebrowser.Browser", pid: 70, name: "Arc")]
        let resolved = AppResolver.resolve(pid: 84568, processBundleID: "company.thebrowser.browser.helper",
                                           apps: apps, parentPID: { _ in 0 })
        XCTAssertEqual(resolved.pid, 70)
        XCTAssertEqual(resolved.bundleID, "company.thebrowser.Browser")
        XCTAssertEqual(resolved.name, "Arc")
    }

    func testTelemostAndItsQtAudioServiceResolveToVisibleApplication() {
        let apps = [app("ru.yandex.desktop.telemost", pid: 82764, name: "Яндекс Телемост")]
        let direct = AppResolver.resolve(pid: 82764, processBundleID: "ru.yandex.desktop.telemost",
                                        apps: apps, parentPID: { _ in 1 })
        XCTAssertEqual(direct.pid, 82764)
        let helper = AppResolver.resolve(pid: 90000, processBundleID: "org.qt-project.QtWebEngineProcess",
                                        apps: apps, parentPID: { $0 == 90000 ? 82764 : 1 })
        XCTAssertEqual(helper.pid, 82764)
        XCTAssertEqual(helper.bundleID, "ru.yandex.desktop.telemost")
        XCTAssertEqual(helper.name, "Яндекс Телемост")
    }

    func testTwoInstancesPreferAncestor() {
        let apps = [
            app("com.google.Chrome", pid: 10, name: "Google Chrome"),
            app("com.google.Chrome", pid: 12, name: "Google Chrome"),
        ]
        let resolved = AppResolver.resolve(
            pid: 99,
            processBundleID: "com.google.Chrome.helper",
            apps: apps,
            parentPID: { pid in pid == 99 ? 12 : 1 }
        )
        XCTAssertEqual(resolved.pid, 12)
    }

    func testZoomSiblingHelpersAndAudioDeviceResolveToZoom() {
        let zoom = app("us.zoom.xos", pid: 70, name: "Zoom")
        for bundle in ["us.zoom.aomhost", "US.ZOOM.CptHost", "us.zoom.ZoomCefHelper", "zoom.us.ZoomAudioDevice"] {
            let helper = app(bundle, pid: 71, name: "Audio helper", ordinary: true)
            let result = AppResolver.resolve(pid: 71, processBundleID: bundle, apps: [zoom, helper], parentPID: { _ in 1 })
            XCTAssertEqual(result.pid, 70)
            XCTAssertEqual(result.bundleID, "us.zoom.xos")
            XCTAssertTrue(DetectorConfig().allows(MicClient(pid: result.pid, processBundleID: bundle,
                appBundleID: result.bundleID, appName: result.name)))
        }
    }

    func testZoomFallbackDoesNotInventOwnerAndRespectsKnownParent() {
        let zoom = app("us.zoom.xos", pid: 70, name: "Zoom")
        let dia = app("company.thebrowser.dia", pid: 80, name: "Dia")
        let result = AppResolver.resolve(pid: 71, processBundleID: "us.zoom.aomhost", apps: [zoom, dia],
                                         parentPID: { $0 == 71 ? 80 : 1 })
        XCTAssertEqual(result.bundleID, dia.bundleID)
        let orphan = AppResolver.resolve(pid: 71, processBundleID: "zoom.us.ZoomAudioDevice", apps: [], parentPID: { _ in 1 })
        XCTAssertFalse(DetectorConfig().allows(MicClient(pid: orphan.pid, processBundleID: "zoom.us.ZoomAudioDevice",
            appBundleID: orphan.bundleID, appName: orphan.name)))
        let unrelated = AppResolver.resolve(pid: 71, processBundleID: "us.zoomish.helper", apps: [zoom], parentPID: { _ in 1 })
        XCTAssertEqual(unrelated.pid, 71)
    }
}
