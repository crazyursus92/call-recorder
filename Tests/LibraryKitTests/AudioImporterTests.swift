import AVFoundation
import XCTest
@testable import LibraryKit

final class AudioImporterTests: XCTestCase {
    private var root: URL!
    private var recordings: URL!

    override func setUpWithError() throws {
        root = Fixtures.tempDir()
        recordings = root.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// Тон заданной длины: в левом канале громкость 0.5, в остальных — тишина.
    private func tone(_ name: String, seconds: Double, rate: Double = 44_100, channels: AVAudioChannelCount = 1,
                      format: AudioFormatID = kAudioFormatMPEG4AAC) throws -> URL {
        let url = root.appendingPathComponent(name)
        var settings: [String: Any] = [AVFormatIDKey: format, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]
        if format == kAudioFormatLinearPCM { settings[AVLinearPCMBitDepthKey] = 16 }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let count = AVAudioFrameCount(seconds * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        buffer.frameLength = count
        for channel in 0..<Int(channels) {
            for i in 0..<Int(count) {
                buffer.floatChannelData![channel][i] = channel == 0 ? 0.5 * sinf(Float(i) * 2 * .pi * 440 / Float(rate)) : 0
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func peak(_ url: URL) throws -> (peak: Float, frames: AVAudioFramePosition, rate: Double, channels: AVAudioChannelCount) {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        return (samples.map(abs).max() ?? 0, file.length, file.fileFormat.sampleRate, file.fileFormat.channelCount)
    }

    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: recordings.path).sorted() }

    func testPhoneRecordingBecomesOrdinaryMeeting() async throws {
        let source = try tone("Разговор с врачом.m4a", seconds: 3)
        let recorded = Date(timeIntervalSince1970: 1_790_000_000)
        try FileManager.default.setAttributes([.creationDate: recorded, .modificationDate: recorded], ofItemAtPath: source.path)
        let before = try Data(contentsOf: source)

        let directory = try await AudioImporter.run(source, into: recordings)
        XCTAssertEqual(try Data(contentsOf: source), before)
        XCTAssertEqual(try names(), [directory.lastPathComponent])

        let meeting = try XCTUnwrap(MeetingLoader.load(directory, folder: .current))
        XCTAssertEqual(meeting.title, "Разговор с врачом")
        XCTAssertEqual(meeting.appName, "Загруженный файл")
        XCTAssertEqual(meeting.status, .notProcessed)
        XCTAssertEqual(meeting.durationSec, 3, accuracy: 0.1)

        let voice = try peak(directory.appendingPathComponent("system.m4a"))
        let mic = try peak(directory.appendingPathComponent("mic.m4a"))
        XCTAssertEqual(voice.peak, 0.5, accuracy: 0.1)
        XCTAssertLessThan(mic.peak, 0.001)
        XCTAssertEqual(voice.frames, mic.frames)
        XCTAssertEqual(voice.rate, 48_000)
        XCTAssertEqual(voice.channels, 1)
    }

    func testRecordingDateComesFromFile() async throws {
        let source = try tone("a.wav", seconds: 1, format: kAudioFormatLinearPCM)
        let recorded = Date(timeIntervalSince1970: 1_790_000_000)
        try FileManager.default.setAttributes([.creationDate: recorded, .modificationDate: recorded], ofItemAtPath: source.path)
        let directory = try await AudioImporter.run(source, into: recordings)
        XCTAssertEqual(MeetingID.date(directory.lastPathComponent), recorded)
        XCTAssertEqual(try XCTUnwrap(MeetingLoader.load(directory, folder: .current)).startedAt, recorded)
    }

    func testStereoKeepsSpeechFromOneChannel() async throws {
        let directory = try await AudioImporter.run(try tone("st.wav", seconds: 1, rate: 22_050, channels: 2, format: kAudioFormatLinearPCM), into: recordings)
        XCTAssertGreaterThan(try peak(directory.appendingPathComponent("system.m4a")).peak, 0.15)
    }

    func testBadFilesLeaveNothingBehind() async throws {
        let text = root.appendingPathComponent("fake.m4a")
        try "не звук".write(to: text, atomically: true, encoding: .utf8)
        for source in [text, root.appendingPathComponent("нет.m4a")] {
            do { _ = try await AudioImporter.run(source, into: recordings); XCTFail("ожидалась ошибка") }
            catch { XCTAssertEqual(error as? AudioImporter.Failure, .unreadable) }
        }
        let good = try tone("ok.m4a", seconds: 1)
        do { _ = try await AudioImporter.run(good, into: root.appendingPathComponent("нет папки")); XCTFail("ожидалась ошибка") }
        catch { XCTAssertEqual(error as? AudioImporter.Failure, .folderUnavailable) }
        XCTAssertEqual(try names(), [])
    }

    func testCancelLeavesNothingBehind() async throws {
        let source = try tone("long.wav", seconds: 600, rate: 16_000, format: kAudioFormatLinearPCM)
        let folder = recordings!
        let started = expectation(description: "начало")
        started.assertForOverFulfill = false
        let task = Task { try await AudioImporter.run(source, into: folder) { _ in started.fulfill() } }
        await fulfillment(of: [started], timeout: 10)
        task.cancel()
        do { _ = try await task.value; XCTFail("ожидалась отмена") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try names(), [])
    }

    func testLeftoversAreRemovedButRecordingsStay() throws {
        for name in [".import-" + UUID().uuidString, ".import-чужое", "20260101-100000-a000"] {
            try FileManager.default.createDirectory(at: recordings.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        AudioImporter.removeLeftovers(in: recordings)
        XCTAssertEqual(try names(), [".import-чужое", "20260101-100000-a000"])
    }
}
