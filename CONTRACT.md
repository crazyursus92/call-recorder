# Контракт

Единственный источник правды между модулями.
Требования продукта: `SPEC.md`. Swift 5.9+ (тулчейн 6.2, языковой режим 5), macOS 14.2+, без внешних зависимостей
(только системные фреймворки), без Xcode-проекта: SwiftPM + скрипт сборки `.app`.

## Главный нефункциональный приоритет: быстро и легковесно

Обязательные пределы (проверяются измерением):

| Состояние | CPU (M-серия) | Память (`phys_footprint`: `footprint <pid>` или `vmmap --summary`) |
|---|---|---|
| простой, автозапись включена | < 0,5 % | < 30 МБ |
| запись двух дорожек | < 3 % | < 50 МБ, без роста за 30 мин |

Правила:
- Аудио-колбэк (IOProc): без выделения памяти, блокировок, логов, Swift-коллекций с ростом, `DispatchQueue.async`
  на каждый буфер. Буферы выделяются заранее. Тяжёлая работа (кодирование, запись) — вне реального времени
  (`ExtAudioFileWriteAsync` или кольцевой буфер + один поток записи).
- Ничего не копится в памяти: AAC пишется на диск порциями по ходу записи.
- Детект микрофона — один опрос в `pollInterval` (1 с) без лишних аллокаций; во время простоя других таймеров нет.
- Только AppKit, без SwiftUI: меню — `NSStatusItem` + `NSMenu`; окна настроек и онбординга — `NSWindow` с AppKit-
  контролами, создаются при открытии и освобождаются при закрытии (footprint возвращается к простою ±5 МБ).
  Исключение — процесс окна «Библиотека» (`CallRecorder --library`, раздел ниже): он на SwiftUI, но SwiftUI лежит только
  в `libLibraryRuntime.dylib`, которую основной бинарник грузит через `dlopen` лишь в этом режиме. Основной процесс
  (строка меню, запись, очередь) SwiftUI не линкует и не загружает: проверяется по загруженным образам
  (`scripts/check-main-images.sh`), а не только по `otool -L`.
- Загрузка в S3 читает файлы частями (не целиком в память), одна загрузка за раз.
- Логи — `os.Logger`, без записи в файлы на каждое событие. Секреты не логировать.

## Публичные API

Публичные API ниже обязательны: имена, сигнатуры, семантика. Можно добавлять своё `public`, нельзя менять описанное.

## Каталоги на диске

- Корень данных: `$CALLRECORDER_HOME`, иначе `~/Library/Application Support/CallRecorder`. Тесты всегда задают временный корень.
- Папка записей: по умолчанию `<root>/recordings`. Пользователь может выбрать другую (настройка «Папка записей»,
  ключ UserDefaults `recordingsFolder` — абсолютный путь, пусто = по умолчанию). `$CALLRECORDER_HOME` главнее
  настройки: при нём папка всегда `<root>/recordings`. Служебные файлы (`upload-queue.json`, `public/`,
  отладочные снимки) остаются в `<root>`; папка записей не может быть внутри `<root>` или содержать его.
  - Смена папки действует на новые записи; уже сделанные остаются на месте. Прежняя папка запоминается
    (`recordingsFolderPrevious`) для кнопки «Перенести существующие записи».
  - Перенос — только по явной команде с подтверждением. Переносятся каталоги с именем вида `recording_id` целиком
    (rename на том же томе; между томами — копия во временный каталог, rename, затем удаление исходного).
    Идущая запись, сохраняемые записи и запись, файл которой выгружается в этот момент, пропускаются.
    Очередь загрузки получает новый путь (`upload-queue.json`, `upload.json` в новом каталоге);
    recovery и постановка в очередь при запуске работают по текущей папке.
  - Выбранной папки нет при запуске (отключённый диск): ошибка в меню, окне управления и публичном статусе,
    запись не начинается. Папку не создаём и в путь по умолчанию молча не пишем. Папку по умолчанию создаём сами.
- Запись: `<папка записей>/<recording_id>/`. Внутри:
  - во время записи: `mic.aac`, `system.aac` (AAC в ADTS: файл цел при любом обрыве), `capture.json`;
  - после остановки или восстановления: `mic.m4a`, `system.m4a` (ADTS удалены), `capture.json` со статусом `finalized`;
  - `screen.mov` — только при настройке `recordScreen` (по умолчанию выключена) и разрешении «Запись экрана»:
    H.264 основного дисплея, 5 кадров/с, ширина до 1920, фрагменты по 10 с; свои окна CallRecorder не попадают.
    Начинается вместе со звуком (без кадров файл удаляется), в S3 не выгружается, обработка его не читает.
    Без разрешения или при сбое видео звук пишется как обычно, а в меню и окне видна причина;
  - `session.json` пишет приложение при старте записи: `{"app":..., "app_name":..., "window_title":...|null}`;
    при ручном старте без источника `app` = `"manual"`, `app_name` = `"Вручную"`;
  - необязательный `speakers.jsonl` пишет отдельный speaker-tracker при автоматической записи Zoom/Телемоста;
    после остановки трекера приложение потоково собирает `speakers.json` (схема ниже), в том числе при recovery;
    оборванная последняя строка JSONL отбрасывается, живой writer защищён файловой блокировкой;
  - `meta.json` пишет приложение после финализации (схема в SPEC.md + необязательное
    `"speakers":{"file":"speakers.json","schema":1}` только при наличии файла);
  - `upload.json` пишет UploadKit (состояние загрузки); поле `uploaded_at` — признак завершённой загрузки.
- Очередь загрузки: `<root>/upload-queue.json`.
- Источник правды для загрузки — каталоги, не очередь: при запуске приложение ставит в очередь (идемпотентно)
  каждый finalized-каталог с обеими дорожками без `uploaded_at`, достраивая `meta.json` при необходимости.
- Выгрузка в S3 необязательна: ключ `s3Upload`. При первом запуске версии с переключателем он записывается как
  «S3 настроен (эндпойнт, бакет и ключи в Keychain)»: у существующего пользователя выгрузка остаётся, у нового — выключена.
  Выключено или S3 не настроен → очередь не запускается и не ретраит, новые записи в неё не ставятся,
  в меню «Выгрузка выключена», ошибок выгрузки в статусе нет. Включение обратно ставит в очередь
  невыгруженные записи (по `upload.json`) после вопроса «Выгрузить N прошлых записей?»; ответ «Только новые»
  пишет `s3UploadSince` (секунды с 1970): записи, начатые раньше, не выгружаются и убираются из очереди.
  Recovery выполняется до разрешения новых записей и только над списком, снятым до старта детектора.

`capture.json` (CaptureKit): `{"status":"recording"|"finalized","started_at":"<ISO8601 с зоной>","ended_at":null|"...","sample_rate":48000,"frames":<кадров на дорожку>}`.
`frames` во время записи обновляется не реже раза в 10 с. Записи атомарные (временный файл + rename).

`speakers.json`: `{"schema":1,"app":"<bundle id>","samples":[{"t":0.0,"name":null,"conf":0.0,"how":"border","reason":"no-border"}]}`.
`t` — секунды от `capture.json.started_at`, далее монотонные часы; при финализации сэмплы за концом дорожек отбрасываются.
`name` — строка или null, `conf` — 0…1, `how` — `border` или `speaker-view`; `reason` объясняет результат эвристики.
JSONL начинается строкой `{"schema":1,"app":"<bundle id>"}`, далее по одному сэмплу в строке: смена имени или
не реже 10 с при том же имени. Распознанные метки «(Я)/(You)/Вы» исключают свою плитку. Изображения не сохраняются.
Настройка `speakerDetection` по умолчанию true; трекер запускается только при праве «Запись экрана» для разрешённого
автоматического источника `us.zoom.xos` / `ru.yandex.desktop.telemost`. Нет права/выключена настройка/ручная запись —
обычная аудиозапись без этого необязательного файла. Основной процесс не загружает Vision/ScreenCaptureKit.

## recording_id и ключи S3

Автоматический разбор: настройка `autoAnalysis` (по умолчанию выключена) и сервис `analysisService`
(`claude-code` | `codex-cli` | `ollama` | `anthropic-api` | `openai-api`, общий с листом «Разобрать»).
Для `ollama` — `analysisOllamaURL` и `analysisOllamaModel` (пусто — адрес по умолчанию и первая модель из `/api/tags`),
для API — `analysisAnthropicModel` и `analysisOpenAIModel` (пусто — модель по умолчанию). Ключи API — в Связке ключей,
service `CallRecorder.AnalysisAPI`, account `anthropic-api` или `openai-api`; в UserDefaults и в логи не попадают. После успешного `--process <каталог>` процесс обработки
запускает отдельный `CallRecorder --analyze <каталог>` в своей сессии и не ждёт его. `--analyze` ждёт блокировку
`<root>/auto-analysis.lock` (разборы по одному), заново проверяет настройку и делает шаблоны `summary` и `decisions`,
у которых нет результата для текущего `transcript.json`. Результаты — в `analysis.json` записи; в S3 он не уходит.

Своё название встречи — необязательный `title.json` в каталоге записи:
`{"schema":1,"title":"…","updated_at":"<ISO 8601>"}`. Пишет только Библиотека; `meta.json` при этом не меняется.
Библиотека и `/v1/recordings` показывают его вместо `window_title` (и вместо названия из `import.json`);
пустое название удаляет файл. Файл другой схемы или битый читается как «своего названия нет».

Необязательное поле `meta.json` для связанных частей встречи:
`"split":{"reason":"title-changed"|"manual","previous_id":"...","next_id":"..."}`.
В первой части есть `next_id`, в следующей — `previous_id`; отсутствующие ссылки опускаются.
Промежуточная часть цепочки может содержать обе ссылки; `reason` тогда описывает последнее,
исходящее разделение. Точная причина каждой границы также присутствует в событии `recording_split`.
Без разделения поле `split` отсутствует. Связи сохраняются и при восстановлении после сбоя.

- `recording_id` = `yyyyMMdd-HHmmss-xxxx`: локальное время старта, `xxxx` — 4 символа `[a-z0-9]`. Создаёт приложение.
- Ключи: `<prefix>/YYYY/MM/DD/<recording_id>/{mic.m4a,system.m4a,[speakers.json],meta.json}`; дата берётся из `recording_id`.
  `prefix` по умолчанию `calls`, без ведущего и завершающего `/`.
- Порядок: `mic.m4a`, `system.m4a`, `speakers.json` (если есть), затем `meta.json` строго последним после подтверждения всех файлов.

### Копия в S3 всего, кроме звука

Отдельный проход `ExtrasSync` (UploadKit) отправляет то, что не входит в очередь звука, только когда выгрузка в S3
включена и настроена. Ключ S3 по-прежнему только на запись (PutObject): из S3 ничего не читается и не удаляется,
изменённый файл перезаписывается тем же ключом.

- `<prefix>/YYYY/MM/DD/<recording_id>/transcript.json` и `transcript.md` — для записей, чей звук уже выгружен
  (`upload.json` с `uploaded_at`), и для встреч, перенесённых из заметок (`import.json`). После переименования
  говорящих или повторной обработки файлы отправляются снова.
- `<prefix>/YYYY/MM/DD/<recording_id>/title.json` — название, заданное в Библиотеке, по тому же правилу, что и расшифровки.
- `<prefix>/people/<person_id>.md` — карточки людей (см. «Банк голосов»).
- `<prefix>/people/voices.sqlite.enc` — копия банка голосов (SQLite backup), зашифрованная AES-GCM 256:
  `CRVB1` + nonce (12 байт) + шифротекст + тег (16 байт), `CRVB1` — ещё и связанные данные. Ключ — 32 случайных байта
  в Связке ключей этого Mac (service `CallRecorder.Backup`, только этот Mac), создаётся при первой отправке.
  Текст ключа для менеджера паролей — `crvb1-` + base64 (кнопка «Скопировать ключ резервной копии» в настройках S3).
  Без ключа копия голосов не отправляется: в S3 никогда не уходит незашифрованный банк.
- Что уже отправлено, хранится в `<root>/extras-sync.json` (SHA-256 содержимого по ключу объекта; для голосов
  ещё и отпечаток ключа). Неудачная отправка повторяется при следующем проходе.
- Поводы для прохода: запуск, изменения очереди и обработки, правки людей (`--voices`), конец `--process`, перенос
  заметок. Процессы окон сообщают о правках уведомлением `org.aozhiganov.callrecorder.extras.changed`.

Восстановление на новом Mac: файл `voices.sqlite.enc` человек скачивает из S3 сам, затем «Восстановить из файла…»
в настройках S3. Ключ из Связки ключей пробуется первым, иначе приложение спрашивает текст ключа. Прежний банк
остаётся рядом как `voicebank.sqlite.before-restore-<время>`, ключ сохраняется в Связку, карточки людей пересобираются.

## CaptureKit

```swift
public struct CaptureConfig: Sendable { public var bitrate: Int = 64_000; public var sampleRate: Double = 48_000; public init() }
public struct CaptureResult: Sendable, Equatable {
    public let directory: URL; public let micURL: URL; public let systemURL: URL   // .m4a
    public let startedAt: Date; public let endedAt: Date
    public let durationSec: Double; public let sampleRate: Int
    public init(directory: URL, micURL: URL, systemURL: URL, startedAt: Date, endedAt: Date, durationSec: Double, sampleRate: Int)
}
public final class CallCapture {                       // вызовы с одного потока (в приложении — main)
    public init(directory: URL, config: CaptureConfig = .init())
    public var isRunning: Bool { get }
    public var onError: ((Error) -> Void)?             // фатальная ошибка во время записи, вызывается на main
    public func start() throws                         // создаёт каталог, ADTS-файлы, capture.json
    public func stop() throws -> CaptureResult         // останавливает, ремукс в m4a, удаляет ADTS
}
public enum CaptureRecovery {
    /// Каталоги с capture.json status=recording (приложение упало, Mac выключился).
    public static func unfinished(in recordingsRoot: URL) -> [URL]
    /// Ремукс того, что успело записаться; endedAt = startedAt + длительность по кадрам.
    public static func recover(directory: URL) throws -> CaptureResult
}
public enum PermissionState: String, Sendable { case granted, denied, notDetermined, unknown }
public enum AudioPermissions {
    public static func microphone() -> PermissionState
    public static func requestMicrophone() async -> Bool
    public static func systemAudio() -> PermissionState          // «Запись системного звука» (TCC kTCCServiceAudioCapture)
    public static func requestSystemAudio() async -> Bool
}
```
Требования: две дорожки моно, 48 кГц, AAC 64 кбит/с; одинаковое число кадров в обеих (общий старт, рассинхрон
< 100 мс за 30 мин); system — process tap всей системы, кроме своего процесса; без виртуальных драйверов;
смена устройства ввода/вывода во время записи не обрывает файл; Mac засыпает — данные на диске целы.

## DetectKit

```swift
public struct MicClient: Sendable, Equatable {
    public let pid: pid_t
    public let processBundleID: String    // как видит Core Audio (может быть helper)
    public let appBundleID: String        // видимое приложение: com.google.Chrome, а не ...helper
    public let appName: String
    public init(pid: pid_t, processBundleID: String, appBundleID: String, appName: String)
}
public enum MicUsage { public static func activeClients(excludingPID: pid_t = getpid()) -> [MicClient] }
public struct DetectorConfig: Sendable, Equatable {
    public var startDelay: TimeInterval = 4; public var stopDelay: TimeInterval = 45
    public var pollInterval: TimeInterval = 1; public var exclusions: [String] = []   // префикс bundle id или точное имя
    public init()
}
public final class CallDetector {                      // только main
    public init(config: DetectorConfig,
                clients: @escaping () -> [MicClient] = { MicUsage.activeClients() },
                now: @escaping () -> Date = Date.init)
    public var onStart: ((MicClient) -> Void)?         // микрофон занят (не исключённым приложением) непрерывно startDelay
    public var onStop: (() -> Void)?                   // после onStart микрофон свободен непрерывно stopDelay
    public private(set) var isCallActive: Bool
    public func start()                                // таймер pollInterval на main
    public func stop()
    public func update(config: DetectorConfig)
    public func tick()                                 // один шаг опроса (для тестов и таймера)
    public func suppressUntilMicReleased()             // после ручной остановки: не стартовать, пока микрофон не освободится;
                                                       // действует и до истечения startDelay
    public func reset()                                // забыть состояние (isCallActive=false, отсчёты), без колбэков; startDelay заново
    public var isReady: Bool { get }                   // первичный снимок MicUsage готов (инициализация не на main)
}
public enum WindowInfo {
    public static func title(pid: pid_t) -> String?    // заголовок фокусного/главного окна приложения, nil если нельзя
    public static func accessibilityTrusted(prompt: Bool) -> Bool
}
```

## UploadKit

```swift
public struct S3Config: Codable, Sendable, Equatable {
    public var endpoint: URL; public var region: String; public var bucket: String
    public var prefix: String = "calls"; public var pathStyle: Bool = true
    public init(endpoint: URL, region: String, bucket: String, prefix: String = "calls", pathStyle: Bool = true)
}
public struct S3Credentials: Sendable, Equatable {
    public let accessKeyId: String; public let secretAccessKey: String
    public init(accessKeyId: String, secretAccessKey: String)
}
public enum CredentialStore {                          // Keychain, service "CallRecorder.S3"
    public static func load() -> S3Credentials?
    public static func save(_ c: S3Credentials) throws
    public static func delete()
}
public enum UploadState: String, Codable, Sendable { case pending, uploading, waitingRetry, done, failed }
public struct UploadItemStatus: Sendable, Equatable {
    public let recordingId: String; public let state: UploadState
    public let bytesSent: Int64; public let bytesTotal: Int64
    public let attempts: Int; public let lastError: String?; public let nextRetryAt: Date?
}
public final class UploadQueue {                       // потокобезопасна; onChange может вызываться не на main
    public init(root: URL, config: @escaping @Sendable () -> (S3Config, S3Credentials)?)
    public var onChange: (@Sendable ([UploadItemStatus]) -> Void)?
    public func enqueue(recordingDirectory: URL, recordingId: String)   // идемпотентно; mic.m4a, system.m4a, [speakers.json], meta.json
    public func start()                                // поднимает очередь с диска, следит за сетью
    public func retryNow()
    public func statuses() -> [UploadItemStatus]
    public func cleanup(retentionDays: Int)            // удаляет каталоги записей, загруженных раньше N дней назад
    public func testConnection() async throws          // PutObject <prefix>/_healthcheck/<hostname>.txt; диск не трогает
    public func configChanged()                        // будит воркер; failed из-за авторизации/конфига → pending
    // проверка конфига: S3Config.validate(_:) -> String?  (nil = ок, иначе текст ошибки по-русски)
    // Добавлено (папка записей, необязательный S3):
    public func cleanup(retentionDays: Int, recordings: URL)    // то же в выбранной папке записей
    public func suspend()                              // выгрузка выключена: воркер и монитор сети стоят, очередь на диске цела
    public func hold(recordingId: String) -> Bool      // перенос каталога: не брать в работу; false — файл выгружается сейчас
    public func relocate(recordingId: String, to: URL) // каталог перенесён: новый путь в очереди, снять удержание
    public func release(recordingId: String)           // перенос не удался: снять удержание
    public func discard(recordingIds: [String])        // убрать из очереди («Только новые»), upload.json не трогается
}
Назначение (endpoint, bucket, prefix, pathStyle) фиксируется для записи при начале её загрузки: все объекты
идут в одно назначение. Если назначение сменилось до `uploaded_at`, запись выгружается в новое заново целиком.
```
Требования: SigV4 (проверка тестовым вектором AWS); файлы до 8 МиБ — PutObject, больше — multipart с частями 8 МиБ;
uploadId и ETag частей сохраняются на диск, после перезапуска докачка с первой незавершённой части; `NoSuchUpload` —
новый multipart; backoff 2^n с (максимум 10 мин) плюс немедленный повтор при появлении сети; не вызывать ListParts,
AbortMultipartUpload, GetObject, HeadObject, ListObjects, DeleteObject (у ключа нет этих прав); сеть — только
настроенный эндпойнт; пока нет конфига или кредов — элементы ждут, не падают.

## CallRecorder.app

- Bundle id `org.aozhiganov.callrecorder`, `LSUIElement`, `LSMinimumSystemVersion` 14.2, версия 0.1.0,
  `NSMicrophoneUsageDescription`, `NSAudioCaptureUsageDescription` (по-русски).
- `scripts/build-app.sh` → `build/CallRecorder.app`, подпись идентичностью `Apple Development` (переменная
  `SIGN_IDENTITY`, иначе первая найденная, иначе ad-hoc с предупреждением), без hardened runtime, без sandbox.
- Автозапись по умолчанию выключена. Красная точка в меню при записи, системный звук при старте.
- UserDefaults: `autoRecord` (false), `startDelay` (4), `stopDelay` (45), `exclusions` ([]), `retentionDays` (7),
  `launchAtLogin` (false), `s3Endpoint`, `s3Region`, `s3Bucket`, `s3Prefix` ("calls"), `s3PathStyle` (true),
  `recordingsFolder` (""), `recordingsFolderPrevious` (""), `s3Upload` (см. выше), `s3UploadSince` (0).
- Секреты только через `CredentialStore`. UI на русском.

## Окно «Библиотека»

`CallRecorder --library [<recording_id>]` — отдельный процесс с окном на SwiftUI (список встреч, плеер двух дорожек,
расшифровка). Устроен по образцу `--settings`: запускается основным процессом с токеном и pid родителя
в окружении (`CALLRECORDER_CONTROL_TOKEN`, `CALLRECORDER_PARENT_PID`), повторный вызов поднимает уже открытое окно
(с `<recording_id>` — переключает его на встречу), окно закрывается вместе с основным процессом. В тулбаре — управление записью: основной процесс шлёт снимок состояния
`org.aozhiganov.callrecorder.control.status` (фаза, автозапись, источник, начало, ошибка, загрузка, `iconHidden`),
окно отвечает командами `control.command` с токеном (`toggleRecording`, `splitRecording`, `setAutoRecord`, `retryUpload`,
`openSettings`, `openFolder`, `requestStatus`). Отдельного окна управления больше нет.
Снимок состояния тоже несёт `token`: окно принимает только состояние своего основного процесса, поэтому вторая
запущенная копия CallRecorder (например, сборка из папки проекта) его не перебивает. Если ответа на нажатие нет 4 с,
кнопка снова доступна, а над списком появляется полоса «CallRecorder не ответил на нажатие». Основной процесс пишет
каждую принятую и отклонённую команду в журнал (`subsystem == "org.aozhiganov.callrecorder"`, категория `control`).
Если запуск записи упёрся в разрешение macOS, снимок несёт `permission` (`microphone` или `systemAudio`) и
`permissionNeedsRestart` (разрешение уже выдано, но действует только в новом процессе). Библиотека показывает, какое
разрешение нужно, кнопку открыть его раздел Системных настроек и «Перезапустить CallRecorder»; после перезапуска из
Библиотеки (`--relaunch-after-exit <pid> --open-library`) она открывается снова. Пока решения не было, macOS спрашивает сама.
Возвращаясь в окно (например, из Системных настроек), Библиотека запрашивает свежий статус. Открывается из меню
(«Библиотека…», ⌃⌥⌘M), повторным запуском приложения, сама — если значок не поместился в строку меню, по `callrecorder://library` и `callrecorder://meeting/<recording_id>` (идентификатор строго
`yyyyMMdd-HHmmss-xxxx`; ссылки подчиняются настройке `urlCommands`, как остальные).

- SwiftUI живёт только в `libLibraryRuntime.dylib` (`Contents/Frameworks`, точка входа `callrecRunLibrary`); логика
  чтения записей и обработки без UI — в статической библиотеке `LibraryKit`, которая **не** зависит от ProcessKit:
  форматы читаются терпимо, по контракту выше (неизвестные поля пропускаются, схема не `1` — понятное сообщение).
- Список: текущая папка записей и `recordingsFolderPrevious`; при `$CALLRECORDER_HOME` — только `<root>/recordings`.
  Обновление по событиям файловой системы (FSEvents), без опроса. Окно ничего не удаляет и не переносит.
- Обработка запускается только по кнопке: `--process <dir> [--from-stage <этап>]` (прогресс — JSON Lines со stdout),
  отмена — `SIGINT`; запись под `.processing.lock` (её обрабатывает очередь) не запускается второй раз. При закрытии
  окна запущенная им обработка получает `SIGTERM` (приостановка, этап остаётся `pending`). Модель скачивается только
  по явному нажатию: `--install-model <id>`.
- Отладочные ключи для снимков собственного окна: `--snapshot <png> [--appearance light|dark] [--seek <сек>] [--play <сек>]`.

## Обработка записи

Обработка читает каталог с `capture.json` в состоянии `finalized` и обеими дорожками `mic.m4a` и `system.m4a`.
Работа выполняется с QoS utility в отдельном процессе `CallRecorder --process`. Только этот режим загружает
динамическую библиотеку обработки через `dlopen`. Сторонние зависимости разрешены внутри этой библиотеки.
Каталоги записей, `meta.json`, имена дорожек, ключи и порядок загрузки S3 сохраняют прежний формат.
`processing.json` и служебные файлы обработки хранятся локально и в S3 не выгружаются; `transcript.json` и
`transcript.md` уходят в S3 отдельным проходом (см. «Копия в S3 всего, кроме звука»).

### Состояние и возобновление

`processing.json` хранится в каталоге записи. Его отсутствие означает, что обработка ещё не началась.
Во всех форматах ниже `schema` — целое число, сейчас `1`. Читатели пропускают незнакомые поля знакомой схемы.
При неподдерживаемой версии схемы обработчик завершает работу с ошибкой и сохраняет файлы как есть.
Абсолютные даты записываются в UTC в ISO 8601. Порядок этапов фиксирован:

1. `transcribe-mic` — WhisperKit и VAD.
2. `transcribe-system` — то же для системной дорожки.
3. `diarize` — FluidAudio offline, только `system`.
4. `identify` — фильтрация фраз на тишине и эха, сопоставление кластеров с именами и слияние дорожек по времени.
5. `export` — публикация `transcript.json` и `transcript.md`.
6. `llm` — зарезервированный этап после экспорта со статусом `disabled` на этапе 2.

Для каждого этапа обязательны `status`, `attempts`, `started_at`, `finished_at`, `error` и `models`.
`attempts` — число начатых попыток за жизнь состояния данной записи, включая прерванные. Даты относятся
к последней попытке и равны null до её начала или завершения соответственно. `error` — null либо объект
с машинным `code` и кратким `message` для пользователя. `models` содержит версии ресурсов последней попытки
по роли: `asr` и `diarizer`. Для каждой роли обязательны `engine`, `engine_version`, `id` и неизменяемая
`revision` комплекта весов и вспомогательных файлов. Пустой объект означает отсутствие использованных моделей.
`asr_model` верхнего уровня хранит выбранный вариант для обеих дорожек. `updated_at` и монотонно растущий
целочисленный `revision` меняются при каждой публикации состояния.

```json
{
  "schema": 1,
  "revision": 4,
  "updated_at": "2026-12-16T09:00:15Z",
  "asr_model": "large-v3-turbo",
  "stages": {
    "transcribe-mic": {
      "status": "succeeded", "attempts": 1,
      "started_at": "2026-12-16T09:00:00Z", "finished_at": "2026-12-16T09:00:15Z", "error": null,
      "models": {"asr": {"engine": "WhisperKit", "engine_version": "1.1.1", "id": "large-v3-turbo", "revision": "example-r1"}}
    },
    "transcribe-system": {"status": "pending", "attempts": 0, "started_at": null, "finished_at": null, "error": null, "models": {}},
    "diarize": {"status": "pending", "attempts": 0, "started_at": null, "finished_at": null, "error": null, "models": {}},
    "identify": {"status": "pending", "attempts": 0, "started_at": null, "finished_at": null, "error": null, "models": {}},
    "export": {"status": "pending", "attempts": 0, "started_at": null, "finished_at": null, "error": null, "models": {}},
    "llm": {"status": "disabled", "attempts": 0, "started_at": null, "finished_at": null, "error": null, "models": {}}
  }
}
```

Статусы: `pending` — ожидает, `running` — идёт попытка, `succeeded` — результат зафиксирован,
`blocked` — ждёт ресурс, `failed` — ошибка попытки, `cancelled` — отменено, `disabled` — этап выключен.
Если модель отсутствует, этап получает `blocked` с кодом `model_missing` и сохраняет метаданные предыдущей попытки.
Ожидание модели счётчик попыток не увеличивает. Очередь ждёт появления модели перед повторным запуском.
Для `failed` и `cancelled` очередь ждёт явного повтора. Прямой вызов CLI без `--from-stage` служит таким повтором.

Промежуточные результаты хранятся в служебном каталоге `.processing/` внутри записи. Каждый этап идемпотентен.
Под блокировкой сначала атомарно записывается `running` с увеличенным счётчиком, затем результаты этапа,
затем `succeeded`. Каждый файл публикуется через временный файл на том же томе и атомарный rename.
После сбоя новый владелец блокировки повторяет первый незавершённый этап с начала. Состояние `running` без
владельца блокировки означает прерванную попытку. Только `succeeded` с пригодными результатами позволяет
пропустить этап. Если результат отсутствует или повреждён, обработчик сбрасывает этот этап и все последующие.

`--from-stage` атомарно переводит выбранный и последующие включённые этапы в `pending` до изменения их файлов.
Счётчики, даты и модели последней попытки сохраняются. Ошибки сбрасываются. Предыдущие этапы должны иметь
валидные зафиксированные результаты, иначе CLI сообщает, с какого этапа начать повтор. Изменение варианта
Whisper после начала расшифровки требует повтора с `transcribe-mic`. При продолжении расшифровки второй
дорожки используется комплект модели, зафиксированный успешной первой дорожкой. При явном перезапуске
с `transcribe-mic` можно взять актуальный комплект выбранного варианта.

`transcript.json` самодостаточен и заменяется атомарно. Библиотека может показывать существующий файл
поддерживаемой схемы во время повтора и после его ошибки. `processing.json` отдельно показывает состояние
обновления. Экспорт сначала публикует JSON, затем производный Markdown. При запуске обработки отсутствующий
или устаревший Markdown восстанавливается из опубликованного JSON под блокировкой.
Очередь обрабатывает по одной записи и учитывает настройки «Обрабатывать только от сети»
и «Не обрабатывать во время записи». Обе настройки по умолчанию включены. Если условие перестало выполняться, очередь приостанавливает работника
через `SIGTERM` и возобновляет с незавершённого этапа после восстановления условия.
При первом запуске menu-bar версии с этой настройкой `processingAutoSince` сохраняется в UserDefaults
как время в секундах с 1970. Новая автоматическая обработка начинается для сохранённых записей с
`capture.json.started_at >= processingAutoSince`. Старые записи запускаются через явный `--process <dir>`.
При наличии состояния обработки очередь возобновляет незавершённые этапы по обычным правилам независимо
от даты начала записи. При отсутствии модели очередь ждёт события публикации комплекта в каталоге моделей.

### Расшифровка JSON

`transcript.json` содержит `schema`, `language`, `segments` и `speakers`. `language` — основной язык
расшифровки, тег BCP 47, либо `und` при неизвестном языке. Времена сегментов, слов и интервалов говорящих —
конечные числа в секундах от `capture.json.started_at`. Интервалы полуоткрытые, `0 <= start_sec < end_sec`,
в пределах дорожки. Сегменты сортируются по `start_sec`, при равенстве сначала `mic`, затем по `end_sec` и
`id` в лексикографическом порядке. Интервалы разных говорящих могут пересекаться.

- У сегмента есть непрозрачный `id`, уникальный в записи, `track` (`mic` или `system`), `speaker_id`
  (ссылка на `speakers[].id` той же дорожки либо null), `text`, `words` и `confidence`. `words` —
  массив объектов с `text`, `start_sec`, `end_sec` и `confidence` в порядке произнесения, внутри сегмента.
  При отсутствии разбивки на слова массив пуст. Уверенность ASR — число 0…1 либо null, если движок её не дал.
  Сегменты `mic` ссылаются на `owner`. На этапе `identify` каждому слову на `system` назначается кластер
  с наибольшим суммарным пересечением, при равенстве — меньший ID. Соседние слова одного кластера
  образуют часть сегмента. Слова без пересечения с кластером присоединяются к ближайшей по времени
  группе с кластером в том же сегменте, при равенстве — к предыдущей. Сегмент без назначений сохраняет
  `speaker_id: null`. Внутреннее вкрапление между частями одного кластера присоединяется к ним,
  если длится менее 0.6 секунды. При делении ID частей образуются добавлением `~1`, `~2` и так далее
  к исходному ID. Без слов применяется то же правило максимального пересечения ко всему сегменту.
  При отсутствии пересечения `speaker_id` равен null.
- ID сегмента создаётся и сохраняется на этапе расшифровки дорожки. При назначении имени, фильтрации соседних
  реплик или повторном экспорте ID оставшегося сегмента сохраняется. Повтор ASR может создать новые ID на
  соответствующей дорожке. В библиотеке ID сегмента имеет смысл в паре с `recording_id`.
- У говорящего есть `id` кластера, уникальный в записи, `track`, `name`, `source`, `confidence`,
  `coverage`, `person_id` и `intervals`. ID удалённого кластера сохраняется при повторе сопоставления имён
  и экспорта, повторная диаризация может его изменить. `person_id` — непрозрачный ID человека в локальном
  банке голосов или null. Одинаковые отображаемые имена не связывают личности.
- `intervals` — речевые интервалы кластера с `start_sec` и `end_sec`, по возрастанию времени, объединённые
  при пересечении внутри одного кластера. Для `system` это интервалы диаризации, в том числе без распознанного
  текста. Для `mic` это речевые интервалы владельца после фильтрации эха. Владельцу отведён ID `owner`,
  источник `owner` и имя из настройки «Моё имя в звонках» либо null.
- `source` — `screen`, `voice-bank`, `manual`, `owner` либо null при отсутствии назначения. Для
  неназванного удалённого кластера `name`, `source`, `person_id`, `confidence` и `coverage` равны null.
  `confidence` и `coverage` находятся в диапазоне 0…1 или равны null, если метрика неприменима.
  Для `screen` это доля взвешенных голосов за выбранное имя и доля длительности речи кластера с пригодной
  экранной меткой соответственно. Для `voice-bank` это оценка совпадения личности по шкале 0…1 и доля
  речи кластера, использованная для сравнения. Для `owner` и `manual` обе метрики равны null.
  Экранные и голосовые назначения являются гипотезами. Один человек из банка не назначается автоматически
  двум одновременно говорящим кластерам. Для экранных имён действует ограничение в один кластер на запись.
  Ручное исправление имеет приоритет и сохраняется при повторном сопоставлении существующего кластера.
  Команда `--voices` публикует правки в локальном
  `speaker-overrides.json` под той же блокировкой. Формат
  `{"schema":1,"overrides":[{"speaker_id":"s1","name":"Анна","person_id":null,"intervals":[{"start_sec":2.4,"end_sec":4.4}]}]}`.
  `intervals` — снимок интервалов кластера на момент правки. Ручная правка с `name: null` снимает назначение.
  При повторе диаризации новым кластерам выдаются новые ID. Прежние правки с интервалами остаются в файле,
  чтобы библиотека могла предложить перенос. Переэкспорт после изменения правок начинается с `identify`.

```json
{
  "schema": 1,
  "language": "ru",
  "segments": [
    {"id": "m-1", "start_sec": 1.25, "end_sec": 2.0, "track": "mic", "speaker_id": "owner",
     "text": "Привет!", "words": [{"text": "Привет!", "start_sec": 1.25, "end_sec": 2.0, "confidence": 0.94}], "confidence": 0.94},
    {"id": "s-1", "start_sec": 2.5, "end_sec": 4.25, "track": "system", "speaker_id": "s1",
     "text": "Добрый день.", "words": [], "confidence": null}
  ],
  "speakers": [
    {"id": "owner", "track": "mic", "name": null, "source": "owner", "person_id": null,
     "confidence": null, "coverage": null, "intervals": [{"start_sec": 1.25, "end_sec": 2.0}]},
    {"id": "s1", "track": "system", "name": "Анна", "source": "screen", "person_id": null,
     "confidence": 0.92, "coverage": 0.55, "intervals": [{"start_sec": 2.4, "end_sec": 4.4}]}
  ]
}
```

### Расшифровка Markdown

`transcript.md` — UTF-8 без BOM, переводы строк LF, один завершающий LF. Первая строка — `# Расшифровка`.
Далее по одному абзацу на сегмент в порядке JSON, с одной пустой строкой между абзацами и после заголовка.
Формат строки — `[HH:MM:SS.mmm] **ИМЯ** (ДОРОЖКА): ТЕКСТ`. Указано начало сегмента с округлением вниз
до миллисекунды, часы содержат минимум две цифры. Имя берётся из `speakers[].name`. Подстановки для
отсутствующих имён — `Я` для владельца, `Собеседник N` для известного кластера и `Собеседник` при null
в `speaker_id` на `system`. Номер `N` начинается с 1 и соответствует позиции кластера среди всех
`system`-кластеров при сортировке по первому интервалу (начало, затем ID). Литералы дорожек — `mic` и
`system`. В имени и тексте серии пробельных символов заменяются одним пробелом, края обрезаются.
Символы `&`, `<`, `>` кодируются HTML-сущностями, обратная косая черта, обратная кавычка, `*`, `_`,
`[`, `]` и `~` экранируются обратной косой чертой. При пустом списке сегментов единственный абзац —
`Речь не распознана.`. Экспорт для чтения и передачи в LLM имеет одинаковый вид:

```markdown
# Расшифровка

[00:00:01.250] **Я** (mic): Привет!

[00:00:02.500] **Анна** (system): Добрый день.
```

### CLI и модели

```text
CallRecorder --process <dir> [--model large-v3-turbo|large-v3] [--from-stage <stage>]
CallRecorder --install-model <large-v3-turbo|large-v3|community-1>
```

`<dir>` — путь к одной завершённой записи, абсолютный либо относительно текущего каталога. Без `--model`
используется сохранённый вариант или `large-v3-turbo` для новой записи. Допустимые значения `--from-stage` —
все включённые этапы от `transcribe-mic` до `export`. Прямой вызов запускает обработку сразу. Настройки
питания и записи применяются планировщиком очереди. Без `--from-stage` повторный вызов для готовой записи
завершается успешно без пересборки. Вызов берёт неблокирующий эксклюзивный `flock` на файле
`.processing.lock` в каталоге записи и держит его до выхода. Файл блокировки не удаляется. Псевдонимы
одного каталога должны разрешаться к тому же файлу блокировки. Перенос или очистка записи должны получить
эту же блокировку либо пропустить запись, пока обработка идёт.

Прогресс — JSON Lines в stdout. У каждой строки `schema`, `at` (UTC), `stage` (имя этапа или null),
`status` (статус этапа или `succeeded`, `failed`, `blocked`, `cancelled`, `interrupted` для завершения
команды), `fraction` (0…1 для текущей попытки или null при неизвестном объёме) и `error` (null или объект
с `code` и `message`). Строка выводится при переходе статуса этапа и при доступном изменении оценки прогресса.
Команда завершает поток итоговой строкой с `stage: null`. Диагностика идёт в stderr. Текст реплик в поток
прогресса и диагностику не попадает.

```json
{"schema":1,"at":"2026-12-16T09:00:04Z","stage":"transcribe-mic","status":"running","fraction":0.25,"error":null}
```

| Код | Результат |
|---|---|
| 0 | Экспорт готов, включая повторный вызов для готовой записи |
| 1 | Ошибка обработки, ввода-вывода или неподдерживаемая версия схемы |
| 64 | Неверные аргументы или недопустимый этап повтора |
| 66 | Каталог записи, манифест финализации или дорожка отсутствуют либо некорректны |
| 69 | Нужный комплект модели недоступен, этап в `blocked` |
| 75 | Блокировка записи уже занята |
| 130 | Отмена через `SIGINT` |
| 143 | Приостановка через `SIGTERM` |

Кнопка «Отменить» в библиотеке посылает `SIGINT`, в терминале его посылает Ctrl-C. Работник завершает текущую
безопасную операцию записи, помечает выполняемый или следующий незавершённый этап `cancelled` и выходит.
`SIGTERM` используется для приостановки, оставляя незавершённый этап `pending`. При обоих сигналах
завершённые этапы сохраняются. При принудительном завершении действует восстановление из `running`.

Комплекты моделей хранятся в `<root>/models/<engine>/<id>/<revision>/`, где `<root>` — корень данных
CallRecorder, а не папка записей. `engine` на диске — `whisperkit` или `fluidaudio`. Варианты WhisperKit
1.1.1 — `large-v3-turbo` и `large-v3`; диаризация — offline `community-1` в FluidAudio 0.18.7.
Комплект включает веса и вспомогательные файлы, необходимые без сети. Команда `--install-model` загружает
один комплект, сообщает прогресс в том же формате JSON Lines со стадией `install-model` и возвращает 0
также при уже установленном пригодном комплекте. Установщик публикует только целый проверенный комплект атомарным переименованием
из временного каталога. `--process` открывает готовые комплекты локально. При отсутствии или неполной
установке требуемого комплекта возвращается `model_missing` с его идентификатором в сообщении. Успешные
предыдущие этапы сохраняются, автоматического скачивания и переключения модели во время обработки нет.

## Банк голосов

Банк хранится в `<root>/voices/voicebank.sqlite`. Каталог имеет права 0700, файл базы — 0600.
`PRAGMA user_version=1`. В базе хранятся непрозрачный ID человека, имя, псевдонимы, ручные решения
и подтверждённые образцы. Образец содержит ID записи и кластера, интервалы на `system`, длительность
чистой речи, источник `manual` или `confirmed`, версию модели и нормализованный вектор.
Один кластер записи имеет один подтверждённый образец. Исправление заменяет прежний образец или
удаляет его, если чистого материала для нового нет. Экранные и голосовые гипотезы сами банк не пополняют.

SQLite сериализует изменения транзакциями. База использует `secure_delete=ON` и журнал `DELETE`.
При удалении человека стираются его образцы и псевдонимы, а связанные ручные назначения снимаются.
При объединении ID источника перенаправляется на ID цели. Образцы и псевдонимы переходят к цели.
Векторы и промежуточные файлы обработки не публикуются в `transcript.*` и не выводятся через CLI,
диагностические логи или stderr. В S3 банк попадает только целиком и только зашифрованным
(`people/voices.sqlite.enc`, см. «Копия в S3 всего, кроме звука»).

Человек может быть в банке без образцов голоса: так появляются люди из перенесённых заметок.

### Карточки людей

`<root>/people/<person_id>.md` (0600, каталог 0700) — карточка в формате Obsidian: шапка YAML (`id`, `name`,
`aliases`, `type: callrecorder-person`), `# Имя`, строка псевдонимов, `## Встречи` (дата, название и ID записи) и
`## Заметки`. Встречи берутся из ручных решений банка и из `people/imported-meetings.json` (связи перенесённых
заметок, ID людей проходят через перенаправления слияний). Всё до `## Заметки` приложение пересобирает после каждой
правки людей; текст под `## Заметки` пишет человек, и он сохраняется. При слиянии заметки источника дописываются
к цели, файл удалённого человека стирается.

### Перенос из архива заметок

`CallRecorder --import-notes <папка> [--owner "Имя, Name"] [--dry-run]` (модуль NotesImport) переносит встречи
и людей из архива Obsidian сервера расшифровки. Папки `personal`, `hr` и `Reels` не читаются никогда.

- Подпапка `Люди`: каждая карточка (кроме `_…`) — человек в банке без голоса. Сравнение только по полному имени.
  Псевдонимы — показанные имена ссылок `[[…/Люди/Имя|Как назвали]]`, кроме общих для нескольких людей и имени
  владельца. Текст карточки дописывается в `## Заметки` под заголовком «Из архива встреч».
- Остальные подпапки: заметка с `s3_recording_id` ложится в каталог этой записи (звук на месте — встреча получает
  расшифровку, иначе встреча только с текстом), заметка с `plaud_file_id` — отдельная встреча с ID из даты и хеша
  файла Plaud и `app_name: Plaud`. Из вариантов расшифровки одного файла берётся `transcript_role: main`.
- Пишутся `transcript.json`/`.md` (реплики владельца — `mic`/`owner`, остальные — `system`, говорящий с человеком
  из банка получает `person_id` и источник `manual`; конец реплики — начало следующей), `analysis.json` с резюме
  (шаблон `summary`, сервис «Архив заметок»), `source-note.md` и последним `import.json`
  (`source`, `title`, `note`, `imported_at`). Для новой встречи — `meta.json`; существующий `meta.json` не меняется,
  библиотека берёт название из `import.json`.
- Каталог с готовым `transcript.json` пропускается: повторный перенос ничего не дублирует. Удаление человека очищает связанные образцы
банка. Анонимные признаки диаризации в каталоге встречи по-прежнему принадлежат её чекпойнту.

### Чекпойнт и сопоставление

Новый `.processing/diarize.json` — приватный файл 0600 с объектом схемы 1 и полями `clusters`
(массив говорящих прежнего формата), `model` (версия модели) и `embeddings` (до одного проверенного
вектора на кластер). Значения `speaker_id` отсылают к `clusters[].id`. Интервалы в секундах от
`capture.json.started_at` перечисляют пригодную эксклюзивную речь, по которой получен вектор.
Старая форма чекпойнта, массив кластеров без векторов, поддерживается. `inspect` показывает для неё
`needs_diarization`. Для новой диаризации без пригодной речи отдельный кластер получает
`insufficient_speech`. Ручное назначение возможно в обоих случаях без пополнения банка.

```json
{
  "schema": 1,
  "clusters": [],
  "model": {"engine":"FluidAudio","engine_version":"0.18.7","id":"community-1","revision":"example-r1"},
  "embeddings": []
}
```

Элемент `embeddings` содержит `speaker_id`, `clean_seconds`, `intervals` и `vector` (256 конечных
чисел). Измерения сравниваются только при совпадении `engine`, `id`, `revision` и размерности.
Технический идентификатор версии меняется при смене пространства векторов. Тяжёлый этап отдаёт
анонимные кластеры и векторы. Этап `identify` работает локально, читает банк и правки и допускает
повтор без загрузки моделей. Это разделение применяется и к будущему удалённому обработчику.
`mic` всегда назначен владельцу и не сопоставляется с банком.

Приоритет имён — `manual`, затем `voice-bank`, затем `screen`. Совпадение использует максимум
косинусного сходства с подтверждёнными образцами каждого человека. Стартовый порог 0.55,
минимальный отрыв от второго человека 0.10. При неоднозначном голосовом совпадении кластер
остаётся неназванным. При отсутствии подходящего голоса допустима экранная гипотеза.
При пересечении речевых интервалов ручное назначение резервирует личность. Среди двух совпавших
автоматических гипотез одного человека преимущество получает более сильная при отрыве не менее
0.10, иначе обе остаются без голосового назначения. В расшифровку пишутся `person_id`,
`confidence` (косинусное сходство) и `coverage` (чистые секунды, делённые на длительность речи
кластера). Ручное `name: null` подавляет автоматическое назначение.

### Команды библиотеки

`CallRecorder --voices` читает один JSON-объект со stdin до EOF (до 1 МиБ) и пишет один JSON-объект
с завершающим LF в stdout. Имена, пути и ID передаются в теле запроса. ML-библиотека не загружается.
Каждый запрос имеет `schema: 1` и `op`. Путь `recording_dir` абсолютный. ID записи — имя каталога.
Идентификаторы людей и кластеров непрозрачны.

| `op` | Поля запроса | Поля `result` |
|---|---|---|
| `list` | — | `people`: объекты `person_id`, `name`, `aliases`, `recording_count`, `samples` |
| `inspect` | `recording_dir` | `speakers`: объекты `speaker_id`, `embedding_status` |
| `assign` | `recording_dir`, `speaker_id`, ровно одно из `person_id` и `name`, необязательно `create_new` при создании человека | `person_id`, `sample_saved`, `embedding_status`, `refresh_error` |
| `confirm` | `recording_dir`, `speaker_id`, необязательно `person_id` или `name` и `create_new` при создании человека | Как у `assign`. Без выбора берёт `person_id` опубликованной голосовой гипотезы или предложенное экраном имя |
| `clear` | `recording_dir`, `speaker_id` | `person_id: null`, `sample_saved: false`, `embedding_status`, `refresh_error` |
| `rename` | `person_id`, `name`, необязательно `aliases` для замены списка | `person_id` |
| `merge` | `source_id`, `target_id` | `person_id` цели |
| `delete` | `person_id` | `person_id` удалённого человека |
| `refresh` | `recording_dirs`, явный список до 100 каталогов | `recordings`: объекты `recording_dir`, `error` (null или машинный код и пояснение) |

Объекты `samples` содержат `recording_id`, `speaker_id`, `track: "system"`, `intervals`,
`clean_seconds`, `source` и `model`. Путь для прослушивания библиотека находит по `recording_id`
в своих папках. `embedding_status` принимает `ready`, `needs_diarization` или `insufficient_speech`.
Неназначенные кластеры берутся из результата диаризации, включая говорящих без распознанного текста.

`assign`, `confirm` и `clear` держат `.processing.lock`, сохраняют решение и образец одной
транзакцией банка и обновляют `speaker-overrides.json` перед повтором `identify → export`.
При прерывании после транзакции следующий `identify` восстанавливает файл правок из банка,
сохраняя прежние правки, которых нет в банке. Если назначение сохранено, но повтор экспорта
не удался, `refresh_error` содержит причину; имеющаяся расшифровка доступна.
`rename`, `merge` и `delete` меняют банк. Обновление других встреч выполняется только с `refresh`.
Один занятый каталог в `refresh` получает свою ошибку и не блокирует обработку остальных.

При создании человека `assign` и `confirm` сравнивают нормализованное имя с именами и псевдонимами
банка. Нормализация сводит серии пробельных символов к одному пробелу и игнорирует регистр.
При совпадении без явного `person_id` команда возвращает `error.code: "person_exists"` и
`error.candidates: [{"person_id":"person-uuid","name":"Анна"}]`, сохраняя банк, правки и состояние записи.
Повтор с выбранным `person_id` назначает существующего человека. `create_new: true` явно разрешает
создать тёзку и применяется при передаче имени или подтверждении экранной гипотезы.

```json
{"schema":1,"op":"assign","recording_dir":"/Users/example/Recordings/20261216-120000-ab12","speaker_id":"s1","name":"Анна"}
```

```json
{"schema":1,"ok":true,"result":{"person_id":"person-uuid","sample_saved":false,"embedding_status":"needs_diarization","refresh_error":null},"error":null}
```

```json
{"schema":1,"ok":false,"result":null,"error":{"code":"busy","message":"Запись уже обрабатывается."}}
```

Код 0 соответствует принятой команде, включая сохранённую правку с `refresh_error` и частичные
результаты `refresh`. Код 64 — неверный или слишком большой запрос (`invalid_request`) либо
совпадение имени (`person_exists`), 66 —
недоступная или необработанная запись (`invalid_recording`, `not_processed`) или отсутствующий
человек/кластер (`not_found`), 75 — занятый каталог или банк (`busy`), 1 — ошибка хранилища,
схемы или обработки (`storage_error`, `unsupported_schema`, `processing_failed`).
