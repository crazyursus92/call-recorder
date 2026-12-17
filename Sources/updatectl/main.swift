// updatectl: ключи и подписи Ed25519 для обновлений. Отдельная программа, в приложение не входит.
// Секретный ключ живёт только в файле с правами 0600: не печатается и не передаётся аргументами.
import CryptoKit
import Foundation

let usage = """
использование:
  updatectl keygen --out <файл>                  новая пара; секрет в файл 0600 (существующий не перезаписывает),
                                                 в stdout — открытый ключ base64
  updatectl sign --key-file <файл> <файл>        подпись точных байтов файла → <файл>.sig (base64)
  updatectl verify --public-key <base64> <файл>  проверяет <файл>.sig; ключей может быть несколько
"""

func die(_ text: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(code)
}

func read(_ path: String) -> Data {
    guard let data = FileManager.default.contents(atPath: path) else { die("не прочитал файл: \(path)") }
    return data
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { die(usage) }
args.removeFirst()

var out = "", keyFile = "", publicKeys: [String] = [], files: [String] = []
var i = 0
while i < args.count {
    let arg = args[i]
    if arg == "--out" || arg == "--key-file" || arg == "--public-key" {
        guard i + 1 < args.count else { die("нет значения у \(arg)\n\n" + usage) }
        i += 1
        switch arg {
        case "--out": out = args[i]
        case "--key-file": keyFile = args[i]
        default: publicKeys.append(args[i])
        }
    } else if arg.hasPrefix("--") {
        die("неизвестный флаг: \(arg)\n\n" + usage)
    } else {
        files.append(arg)
    }
    i += 1
}

switch command {
case "keygen":
    guard !out.isEmpty, files.isEmpty else { die(usage) }
    let key = Curve25519.Signing.PrivateKey()
    // O_EXCL: существующий ключ не перезаписываем; fchmod: umask не должен ослабить права.
    let fd = open(out, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else {
        if errno == EEXIST { die("файл уже существует, существующий ключ не перезаписываю: \(out)") }
        die("не создал файл ключа \(out): \(String(cString: strerror(errno)))")
    }
    fchmod(fd, 0o600)
    let secret = key.rawRepresentation
    let written = secret.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    close(fd)
    guard written == secret.count else { unlink(out); die("не записал ключ целиком: \(out)") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard !keyFile.isEmpty, files.count == 1 else { die(usage) }
    let secret = read(keyFile)
    guard secret.count == 32, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: secret) else {
        die("в файле должен быть секретный ключ на 32 байта: \(keyFile)")
    }
    guard let signature = try? key.signature(for: read(files[0])) else { die("не подписал файл: \(files[0])") }
    let sigPath = files[0] + ".sig"
    guard FileManager.default.createFile(atPath: sigPath, contents: Data(signature.base64EncodedString().utf8)) else {
        die("не записал подпись: \(sigPath)")
    }
    print(sigPath)
case "verify":
    guard !publicKeys.isEmpty, files.count == 1 else { die(usage) }
    var keys: [Curve25519.Signing.PublicKey] = []
    for b64 in publicKeys {
        guard let raw = Data(base64Encoded: b64), raw.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            die("открытый ключ должен быть base64 на 32 байта: \(b64)")
        }
        keys.append(key)
    }
    let sigText = String(decoding: read(files[0] + ".sig"), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let sig = Data(base64Encoded: sigText), sig.count == 64 else {
        die("подпись не читается: \(files[0]).sig", code: 1)
    }
    let data = read(files[0])
    for key in keys where key.isValidSignature(sig, for: data) {
        print("подпись верна")
        exit(0)
    }
    die("подпись не подходит ни к одному ключу", code: 1)
default:
    die("неизвестная команда: \(command)\n\n" + usage)
}
