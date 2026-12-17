import Darwin
import XCTest
@testable import LLMKit

final class CLIRunnerTests: XCTestCase {
    func testDetachedDescendantCannotHoldPipesOpen() async throws {
        for mode in ["success", "timeout", "cancellation"] {
            let directory = makeTempDir()
            let marker = directory.appendingPathComponent("detached")
            defer {
                if let text = try? String(contentsOf: marker, encoding: .utf8), let pid = pid_t(text), pid > 0 {
                    kill(pid, SIGKILL)
                }
                try? FileManager.default.removeItem(at: directory)
            }

            let script = #"""
            use POSIX qw(setsid);
            my ($marker, $mode) = @ARGV;
            my $pid = fork();
            die "fork: $!" unless defined $pid;
            if ($pid == 0) {
                my $grandchild = fork();
                die "fork: $!" unless defined $grandchild;
                exit 0 if $grandchild != 0;
                setsid() != -1 or die "setsid: $!";
                open my $file, '>', "$marker.tmp" or die $!;
                print $file $$;
                close $file or die $!;
                rename "$marker.tmp", $marker or die $!;
                sleep 8;
                exit 0;
            }
            waitpid($pid, 0);
            $| = 1;
            print "stdout";
            print STDERR "stderr";
            for (1..200) {
                last if -f $marker;
                select undef, undef, undef, 0.01;
            }
            die "descendant not ready" unless -f $marker;
            sleep 7 unless $mode eq "success";
            """#
            let timeout: TimeInterval = mode == "timeout" ? 1 : 15
            let start = Date()
            let task = Task {
                try await CLIRunner.run(executable: "/usr/bin/perl",
                                        arguments: ["-e", script, "--", marker.path, mode],
                                        stdin: Data(repeating: 65, count: 2 * 1024 * 1024),
                                        timeout: timeout, environment: [:], currentDirectory: directory)
            }
            if mode == "cancellation" {
                let ready = await waitUntilLLM(timeout: 3) { FileManager.default.fileExists(atPath: marker.path) }
                XCTAssertTrue(ready)
                task.cancel()
            }
            do {
                let result = try await task.value
                XCTAssertEqual(mode, "success")
                XCTAssertEqual(result.status, 0)
                XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "stdout")
                XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "stderr")
            } catch is CancellationError {
                XCTAssertEqual(mode, "cancellation")
            } catch let error as LLMError {
                XCTAssertEqual(mode, "timeout")
                XCTAssertEqual(error, .timeout(timeout))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), mode)
            XCTAssertLessThan(Date().timeIntervalSince(start), 3, mode)
        }
    }
}
