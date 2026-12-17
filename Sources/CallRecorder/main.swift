import AppKit
import CaptureKit
import ProcessKit
import UpdateKit

if CommandLine.arguments.dropFirst().first == "--voices" {
    VoiceCLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
}

if let first = CommandLine.arguments.dropFirst().first, first == "--process" || ProcessingCommand.modelCommands.contains(first) {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if VoiceCLI.shouldProcessLocally(arguments) { VoiceCLI.processLocally(arguments: arguments) }
    exit(ProcessingLoader.run(arguments: arguments))
}

let windowArguments = Array(CommandLine.arguments.dropFirst())
switch windowArguments.first {
case WindowProcess.libraryArg, WindowProcess.settingsArg:
    exit(LibraryLoader.run(arguments: windowArguments))
case "--menu-preview":
    exit(MainActor.assumeIsolated { StatusMenuSnapshot.run(arguments: windowArguments) })
default: break
}

if CommandLine.arguments.dropFirst().first == AppRelaunch.argument {
    exit(AppRelaunch.run(Array(CommandLine.arguments.dropFirst())))
}

if CommandLine.arguments.dropFirst().first == UpdateInstaller.argument {
    exit(UpdateInstaller.run(Array(CommandLine.arguments.dropFirst())))
}

if CommandLine.arguments.dropFirst().first == "--speaker-tracker" {
    exit(SpeakerTrackerLoader.run(arguments: Array(CommandLine.arguments.dropFirst())))
}

if CommandLine.arguments.contains("--diagnose-app") {
    let code = MainActor.assumeIsolated {
        FullAppDiagnostics.run(arguments: Array(CommandLine.arguments.dropFirst()))
    }
    exit(code)
}

// Этот путь не создаёт AppDelegate и не открывает хранилище обычных записей.
if CommandLine.arguments.contains("--diagnose") {
    let code = MainActor.assumeIsolated {
        AppCaptureDiagnostics.run(arguments: Array(CommandLine.arguments.dropFirst()))
    }
    exit(code)
}

// Точка входа: menu-bar приложение без иконки в Dock. С аргументом --settings/--onboarding — процесс окна.
MainActor.assumeIsolated {
    if let mode = WindowProcess.requested {
        WindowApp.run(mode: mode)
    } else {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
