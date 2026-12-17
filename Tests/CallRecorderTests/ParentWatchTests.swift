import XCTest
@testable import CallRecorder

final class ParentWatchTests: XCTestCase {
    func testParentPIDFromEnvironmentOrPPID() {
        XCTAssertEqual(ParentWatch.parentPID(environment: [ParentWatch.pidEnv: "4321"], ppid: 99), 4321)
        XCTAssertEqual(ParentWatch.parentPID(environment: [:], ppid: 99), 99)
        XCTAssertNil(ParentWatch.parentPID(environment: [:], ppid: 1), "родитель launchd — основного нет")
        XCTAssertEqual(ParentWatch.parentPID(environment: [ParentWatch.pidEnv: "abc"], ppid: 77), 77)
    }

    func testFiresWhenWatchedProcessExits() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        let exited = expectation(description: "exit")
        var count = 0
        let src = ParentWatch.watch(pid: p.processIdentifier, queue: DispatchQueue(label: "pw")) { count += 1; exited.fulfill() }
        XCTAssertTrue(ParentWatch.isAlive(p.processIdentifier))
        kill(p.processIdentifier, SIGTERM)          // как штатный SIGTERM основному процессу
        wait(for: [exited], timeout: 5)
        p.waitUntilExit()
        withExtendedLifetime(src) {}
        XCTAssertEqual(count, 1)
    }

    func testFiresImmediatelyForDeadProcess() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        p.waitUntilExit()
        let fired = expectation(description: "dead")
        let src = ParentWatch.watch(pid: p.processIdentifier, queue: DispatchQueue(label: "pw")) { fired.fulfill() }
        wait(for: [fired], timeout: 5)
        withExtendedLifetime(src) {}
    }

    func testLauncherPassesParentPIDToWindowProcess() {
        let env = WindowLauncher.childEnvironment(base: ["HOME": "/x"], token: "t", parent: 555)
        XCTAssertEqual(env[ParentWatch.pidEnv], "555")
        XCTAssertEqual(env[ControlMessage.tokenEnv], "t")
        XCTAssertEqual(env["HOME"], "/x")
        XCTAssertEqual(ParentWatch.parentPID(environment: env, ppid: 1), 555)
    }
}
