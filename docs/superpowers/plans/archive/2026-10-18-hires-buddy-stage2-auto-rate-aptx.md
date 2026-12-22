# HiRes Buddy — этап 2: «Hi-Res» для любых кодеков, Авто-качество, частота источника, aptX HD

> **Archived 2026-12-22: built, then partly replaced.** `AutoQualityController` and `LinkBacklogMonitor` no longer exist;
> Auto's rules are in `Sources/HiResBuddyCore/StreamQuality.swift`. The checks on real headphones that have no written
> result are listed in `docs/measurements/README.md`.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal (обновлено 18.10 по предложениям «как сделал бы профи»: Sony ABR, HCI-измерения, фаззинг, независимая верификация):** Тумблер «Hi-Res» работает с любым поддерживаемым кодеком (LDAC, aptX HD), по умолчанию выбирает подключённые наушники, держит качество LDAC автоматически по состоянию линка, следует за частотой источника без потери потока там, где это возможно, и переживает срыв переговоров без 80-секундных пауз.

**Architecture:** Кодек становится абстракцией (`AudioCodec`) над `LDACEncoder` и новым `AptXHDEncoder` (порт FFmpeg `aptx.c`); `HBAVDTPSession` принимает описание кодека для SET_CONFIGURATION вместо захардкоженного LDAC и умеет RECONFIGURE/SUSPEND. Сигнал качества линка — `SO_NWRITE` транспортного сокета (байты, не ушедшие в bluetoothd) + ошибки записи; `AutoQualityController` переключает EQMID. Частота: слушатель nominal rate на «HiRes Buddy» → реконфигурация потока. UI: «Hi-Res», кодек в статусе, выбор кодека при наличии двух.

**Tech Stack:** то же, что этап 1 (Swift 6.1/SwiftUI, ObjC BTStream, C libldac) + новый C-таргет `CAptX` (FFmpeg `libavcodec/aptx.c`, `aptx.h`, `aptxenc.c`, LGPL-2.1+; совместимо с GPL-3 проекта).

**Spec:** `docs/superpowers/specs/2026-10-16-hires-buddy-design.md` (разделы «Поток, качество и Авто», «aptX HD», «Частота следует за источником», «Панель»).

## Global Constraints

- macOS 15+, Apple Silicon; Swift 6 language mode, strict-concurrency minimal допустимо; `swift test` зелёный и без нового шума.
- Лицензии: FFmpeg aptX — LGPL-2.1+, вендорится в `third_party/ffmpeg-aptx/` с LICENSE-заголовками нетронутыми; libldac — Apache 2.0 нетронут.
- **Никогда не открывать L2CAP PSM 0x19 к наушникам вне старта сессии** (урок этапа 1: DISCOVER при системном A2DP роняет линк). Сведения о кодеках — только из сессии, кэш в UserDefaults `codecCaps.<addr>`.
- Приватный API остаётся внутри `BTStream`; preflight обязателен до любого takeover.
- Анти-цель: никакой путь (ошибка, выход, краш) не оставляет вывод на «HiRes Buddy» и наушники без системного A2DP дольше, чем нужно для реконнекта.
- UI-строки на русском. Тумблер называется «Hi-Res».
- Коммиты с `Co-Authored-By: Claude Fable 5.1 <noreply@anthropic.com>`.

## Review Focus

1. Наушники умеют и LDAC, и aptX HD, пользователь выбрал aptX HD, затем переключил на LDAC во время потока — поток перезапускается без зависания панели и без потери наушников. → Task 6 `testCodecSwitchRestartsSessionCleanly`.
2. Авто-режим на зашумлённом эфире: спуск 990→660 происходит до слышимого провала, подъём не «дребезжит» (не чаще раза в 60 с), ручной выбор качества выключает Авто. → Task 3 `testAutoStepsDownOnSustainedBacklog`, `testAutoDoesNotOscillate`, `testManualQualityDisablesAuto`.
3. Плеер меняет частоту 44.1→96 во время потока: поток переконфигурируется (пауза ≤ 2 с), а не завершается ошибкой; частота выше 96 → 96. → Task 4 `testRateChangeReconfiguresStream`, `testRateAbove96IsClampedTo96`.
4. Наушники без LDAC и без aptX HD (AirPods): тумблер включён → быстрая ошибка «Наушники не поддерживают Hi-Res кодеки» и возврат вывода, без 80-секундного ожидания. → Task 2 `testNoHiResCodecFailsFastAndRestores`.
5. Приватный API недоступен (будущая macOS): ошибка показана сразу, панель не ждёт 80 с. → Task 2 `testPrivateAPIUnavailableShowsErrorImmediately`.

---

## Структура файлов

```
Sources/LDACEncoder/                 (без изменений API; LDACQuality/LDACSampleRate остаются)
Sources/CAptX/                        C-таргет: include/aptx.h, aptx.c, aptxenc.c (из FFmpeg, вендорено через third_party/ffmpeg-aptx/)
Sources/AptXEncoder/AptXHDEncoder.swift
Sources/HiResBuddyCore/
  AudioCodec.swift                    протокол кодека + CodecKind + CodecCapabilities (парсинг vendor-caps в Swift)
  AutoQualityController.swift         Авто-режим по SO_NWRITE/ошибкам
  LinkBacklogMonitor.swift            чтение SO_NWRITE транспортного fd раз в 100 мс
  Streamer.swift                      (modify) принимает `any AudioCodec`, отдаёт backlog, умеет reconfigure(rate:)
  SessionController.swift             (modify) codec selection, auto, default device, fast-fail paths
  AudioCapture.swift                  (modify) rate-change → колбэк вместо ошибки
Sources/BTStream/
  include/BTStream.h                  (modify) HBCodecConfig, HBAVDTPSession codec API, reconfigure
  HBAVDTP.m                           (modify) парсер aptX HD caps (vendor 0x000000D7, codec 0x0024), build SET_CONF для произвольного codec blob
  HBAVDTPSession.m                    (modify) codec-agnostic negotiation, RECONFIGURE (signal 5), fast-fail без восстановления
Sources/HiResBuddy/PanelView.swift    (modify) «Hi-Res», кодек в статусе, Picker кодека, Авто в качестве
Sources/hiresbuddy-cli/main.swift     (modify) --codec ldac|aptxhd, --quality auto
Tests/… по таргетам
```

---

### Task 1: «Hi-Res» в UI и подключённые наушники по умолчанию

**Files:**
- Modify: `Sources/HiResBuddy/PanelView.swift`, `Sources/HiResBuddyCore/SessionController.swift`
- Test: `Tests/HiResBuddyCoreTests/SessionControllerTests.swift`

**Interfaces:**
- Produces: `SessionController.selected` — после `refreshHeadphones()` если `selected == nil` или сохранённое устройство не найдено, выбирается первое `isConnected == true`; ручной выбор в Picker сохраняется (`headphoneAddress`) только когда пользователь выбрал сам (`selectHeadphones(_:)` → persist; авто-выбор не пишет в defaults). Статус-строка панели: «LDAC · поток идёт» / «AAC (система)» — текст кодека из `StreamStats.codecName` (добавить поле `codecName: String`, пока всегда "LDAC").

- [ ] **Step 1: Тесты** — `testConnectedHeadphonesAreSelectedByDefault` (два сопряжённых, второе подключено, нет сохранённого адреса → selected == второе; defaults не изменились), `testSavedSelectionWinsOverConnected` (сохранён адрес отключённого → выбран он), `testManualSelectionIsPersisted`.
- [ ] **Step 2: FAIL → реализовать → PASS.**
- [ ] **Step 3: UI:** `Toggle("Hi-Res")`; подпись под тумблером при неизвестной поддержке — «Кодек определится при первом включении»; в статусе кодек из `stats.codecName`.
- [ ] **Step 4: Commit** `feat(ui): Hi-Res toggle, connected headphones selected by default`.

---

### Task 2: Быстрые отказы без ожидания реконнекта

**Files:**
- Modify: `Sources/BTStream/HBAVDTPSession.m`, `include/BTStream.h`, `Sources/HiResBuddyCore/SessionController.swift`, `Sources/HiResBuddy/PanelView.swift`
- Test: `Tests/BTStreamTests/HBAVDTPSessionTests.m`, `Tests/HiResBuddyCoreTests/SessionControllerTests.swift`

**Interfaces:**
- Produces: `@property(readonly) BOOL tookOver;` на `HBAVDTPSession` (YES после `closeConnection`); `HBErrorNoHiResCodec` (= переименованный `HBErrorNoLDAC`, старое имя остаётся как alias). Контроллер: ожидание реконнекта только если `session.tookOver`; иначе `phase = .error(text)` немедленно и `restoreOutput()`.

- [ ] **Step 1: Тесты** — `testPrivateAPIUnavailableShowsErrorImmediately` (preflight NO → `.error` в течение 1 с, никаких ожиданий, restore вызван), `testNoHiResCodecFailsFastAndRestores` (DISCOVER: только SBC/AAC → `.error("Наушники не поддерживают Hi-Res кодеки")` ≤ 1 с после Failed; takeover был → ждём реконнект, но панель показывает ошибку, не «Возвращаю…»).
- [ ] **Step 2: FAIL → реализовать → PASS.** Панель: текст ошибки всегда виден во время возврата (строка статуса = ошибка, подстрока «возвращаю наушники…» мелким).
- [ ] **Step 3: Commit** `fix: fail fast without a reconnect wait when no takeover happened`.

---

### Task 3: Сигнал линка и Авто-качество (LDAC)

**Files:**
- Create: `Sources/HiResBuddyCore/LinkBacklogMonitor.swift`, `Sources/HiResBuddyCore/AutoQualityController.swift`
- Modify: `Sources/HiResBuddyCore/Streamer.swift` (экспорт backlog), `SessionController.swift`, `PanelView.swift`, `Sources/hiresbuddy-cli/main.swift` (`--quality auto`)
- Test: `Tests/HiResBuddyCoreTests/AutoQualityControllerTests.swift`, `LinkBacklogMonitorTests.swift`

**Interfaces:**
```swift
public struct LinkSample: Sendable { public let backlogBytes: Int; public let writeErrors: Int; public let at: TimeInterval }
public final class LinkBacklogMonitor {           // на stream queue, каждые 100 мс: getsockopt(fd, SOL_SOCKET, SO_NWRITE)
    public init(fd: Int32, now: @escaping () -> TimeInterval)
    public func sample(writeErrors: Int) -> LinkSample
}
public enum QualityMode: Equatable, Codable { case manual(LDACQuality), auto }
public final class AutoQualityController {
    public init(now: @escaping () -> TimeInterval, start: LDACQuality = .hq)
    public private(set) var current: LDACQuality
    /// Возвращает новое качество, если надо переключить. Правила:
    /// - вниз (hq→sq→mq), если backlogBytes > 16 384 (≈130 мс @990) в ≥ 3 сэмплах за последние 2 с, или writeErrors вырос;
    /// - вверх на ступень, если 60 с подряд backlog < 4 096 и нет ошибок; не чаще одного подъёма в 60 с;
    /// - после спуска минимум 20 с без подъёма.
    public func observe(_ s: LinkSample) -> LDACQuality?
}
```
- `Streamer`: `public var backlogBytes: Int` (последний сэмпл), `public var qualityMode: QualityMode` — при `.auto` стример сам вызывает `encoder.setQuality` по решению контроллера; `StreamStats.autoQuality: Bool`, `StreamStats.backlogBytes`.
- UI: сегмент «990 | 660 | 330 | Авто»; при Авто подсветка текущего битрейта; persist `qualityMode` (default `.auto`).

- [ ] **Step 1: Тесты** — `testAutoStepsDownOnSustainedBacklog` (3 сэмпла > 16 384 в 2 с → `.sq`), `testAutoStepsDownOnWriteErrors`, `testAutoStepsUpAfterQuietMinute` (60 с тихо → `.hq`), `testAutoDoesNotOscillate` (после спуска 20 с подъёма нет даже при тишине), `testManualQualityDisablesAuto` (контроллер: выбор 660 → mode manual, observe не вызывается). `LinkBacklogMonitorTests`: socketpair с маленьким SO_SNDBUF: после записи N байт без чтения `backlogBytes ≥ N` (macOS считает SO_NWRITE для unix-сокетов — проверить; если нет — тест через реальный TCP loopback).
- [ ] **Step 2: FAIL → реализовать → PASS.**
- [ ] **Step 3: Ручная проверка на XM4** (с пользователем): Авто при чистом эфире держит 990; с включённым Wi-Fi-трафиком/рядом с микроволновкой уходит на 660 без слышимого провала (субъективно) — результат в отчёт.
- [ ] **Step 4: Commit** `feat: auto quality driven by transport backlog`.

---

### Task 4: Частота следует за источником

**Files:**
- Modify: `Sources/HiResBuddyCore/AudioCapture.swift` (`onRateChange: ((Int) -> Void)?` вместо принудительного возврата), `Streamer.swift` (`reconfigure(sampleRate:)`), `Sources/BTStream/HBAVDTPSession.m` + header (`reconfigureWithSampleRateBit:` — AVDTP RECONFIGURE (signal 0x05) после SUSPEND; если сток отвечает reject → fallback: CLOSE + полный re-OPEN без takeover), `SessionController.swift`, `driver/build.sh` (комментарий: все четыре частоты нужны)
- Test: `Tests/BTStreamTests/HBAVDTPSessionTests.m`, `Tests/HiResBuddyCoreTests/StreamerTests.swift`

**Interfaces:**
- `HBAVDTPSession`: `- (void)reconfigureWithSampleRateBit:(uint8_t)sfBit;` состояние Streaming → Suspended → (RECONFIGURE accept → START) → Streaming; `negotiatedSampleRateBit` обновляется. Reject на RECONFIGURE → CLOSE, OPEN заново с новым SET_CONFIGURATION, транспорт через helper заново (без closeConnection/takeover).
- `Streamer.reconfigure(sampleRate: LDACSampleRate)`: пауза отправки, новый энкодер, сброс пре-ролла, `session.reconfigureWithSampleRateBit`, по Streaming — продолжить. Частоты >96 кГц: `AudioCapture` принудительно ставит 96 000 (единственный случай, когда мы меняем частоту устройства сами).

- [ ] **Step 1: Тесты** — сессия: `testReconfigureAcceptedKeepsTransport` (SUSPEND accept → RECONFIGURE accept → START accept → Streaming, тот же transportFD), `testReconfigureRejectedFallsBackToReopen` (reject 0x05 → CLOSE → DISCOVER… → новый транспорт). Стример: `testRateChangeReconfiguresStream` (источник меняет частоту 48k→96k → stats.sampleRate == 96000, seq продолжается, пауза < 2 с), `testRateAbove96IsClampedTo96`.
- [ ] **Step 2: FAIL → реализовать → PASS.**
- [ ] **Step 3: Ручная проверка на XM4:** VOX с авто-частотой: трек 44.1 → трек 96 → трек 44.1; слышна короткая пауза, поток не падает; панель показывает текущую частоту.
- [ ] **Step 4: Commit** `feat: follow the source sample rate (AVDTP RECONFIGURE with reopen fallback)`.

---

### Task 5: aptX HD — кодер и переговоры

**Files:**
- Create: `third_party/ffmpeg-aptx/{aptx.c,aptx.h,aptxenc.c,LICENSE.LGPL}` (из FFmpeg master, без изменений кроме `#include` путей; удалить зависимости от `avcodec.h` — вынести минимальный shim `aptx_shim.h` с нужными типами), `Sources/CAptX/` (симлинки + shim), `Sources/AptXEncoder/AptXHDEncoder.swift`, `Sources/HiResBuddyCore/AudioCodec.swift`
- Modify: `Sources/BTStream/HBAVDTP.m`, `include/BTStream.h`, `HBAVDTPSession.m`, `Package.swift`
- Test: `Tests/AptXEncoderTests/AptXHDEncoderTests.swift`, `Tests/BTStreamTests/HBAVDTPTests.m`, `HBAVDTPSessionTests.m`

**Interfaces:**
```swift
public enum CodecKind: String, Codable, CaseIterable { case ldac, aptxHD }
public struct CodecCapabilities: Codable, Equatable { public var ldacRates: UInt8; public var aptxHDRates: UInt8; public var aptxHDChannels: UInt8 }  // 0 = нет
public protocol AudioCodec: AnyObject {
    var kind: CodecKind { get }
    var samplesPerFrame: Int { get }          // aptX HD: 4 сэмпла/канал на кодовое слово; пакет = N слов
    var nominalBitrateKbps: Int { get }       // aptX HD @48k = 576
    func encode(_ pcm: UnsafeBufferPointer<Float>) throws -> EncodedPacket?   // EncodedPacket{frames:Int, bytes:[UInt8], hasMediaHeader:Bool}
    func flush() throws -> EncodedPacket?
}
extension LDACEncoder: AudioCodec   // hasMediaHeader = true (1 байт frames)
public final class AptXHDEncoder: AudioCodec {
    public init(sampleRate: LDACSampleRate) throws     // 44.1/48 (aptX HD в A2DP: 44.1 и 48; 88.2/96 не объявляем)
    // упаковка: 24-бит стерео → aptX HD: 4 кадра L/R на 6-байтовое кодовое слово; пакет = ~ (MTU-12)/6 слов; hasMediaHeader = false
}
```
- ObjC: `HBCodecConfig` (`codecType` 0xff, `vendorID` UInt32 LE, `codecID` UInt16 LE, `caps` NSData) — `HBAVDTP` получает `+ (NSData *)setConfigurationPayloadForSEID:intSEID:codec:(HBCodecConfig *)`; `HBAVDTPEndpoint` получает `supportsAptXHD`, `aptxHDSampleRates` (биты: 0x20=44.1, 0x10=48), `aptxHDChannelModes`; `HBAVDTPSession startWithCodec:(HBCodecConfig *) sampleRateBit:` (старый `startWithSampleRateBit:` = LDAC-обёртка); `discoveredCapabilities` → `CodecCapabilities`-совместимый словарь.
- aptX HD vendor: `vendorID 0x000000D7` (Qualcomm), `codecID 0x0024`; caps 2 байта: `[sampleRates(4 бита) | channelMode(4 бита)]` + 4 reserved → SET_CONF `07 0a 00 ff d7 00 00 00 24 00 <sf|cm> 00 00 00 00`. Проверить против bluez `a2dp-codecs.h` (aptx_hd) — зафиксировать в комментарии.
- RTP для aptX HD: заголовок 12 байт, без media payload header, payload type 0x60, timestamp в сэмплах.

- [ ] **Step 1: Тесты кодера** — `testAptXHDEncodesKnownVector` (сравнить первые 24 байта кодирования синуса с эталоном, полученным FFmpeg CLI `ffmpeg -f f32le -ar 48000 -ac 2 -i sine.raw -c:a aptx_hd -f data out.aptxhd` — эталон сгенерировать один раз через `brew`-ffmpeg если есть, иначе записать вектор из самого порта и пометить как snapshot), `testAptXHDBitrateIs576kbps`.
- [ ] **Step 2: Тесты парсера/сессии** — `testParseAptXHDCapabilities` (байты из bluez: `07 0a 00 ff d7 00 00 00 24 00 30 00 00 00 00 00` → supportsAptXHD, rates 0x30), `testSetConfigurationForAptXHD`, `testSessionNegotiatesAptXHDWhenRequested`.
- [ ] **Step 3: FAIL → реализовать → PASS.**
- [ ] **Step 4: Commit** `feat: aptX HD encoder (FFmpeg port) and codec-agnostic AVDTP negotiation`.

---

### Task 6: Кодек в стримере, контроллере и панели + проверка на FreeBuds Pro 4

**Files:**
- Modify: `Sources/HiResBuddyCore/Streamer.swift` (принимает `any AudioCodec`; RTP без media header при `hasMediaHeader == false`), `SessionController.swift` (`@Published var codec: CodecKind` persist `codec.<addr>`; выбор по умолчанию: LDAC если есть, иначе aptX HD; `codecCaps.<addr>` из сессии), `PanelView.swift` (Picker кодека виден, если у наушников ≥ 2 кодека; качество 990/660/330/Авто только для LDAC; статус «aptX HD · 48 kHz · 576 kbps»), `Sources/hiresbuddy-cli/main.swift` (`--codec`)
- Test: `Tests/HiResBuddyCoreTests/StreamerTests.swift`, `SessionControllerTests.swift`

- [ ] **Step 1: Тесты** — `testStreamerSendsAptXHDPacketsWithoutMediaHeader` (fake codec hasMediaHeader false → байт 12 = первый байт payload), `testCodecSwitchRestartsSessionCleanly` (streaming LDAC → `codec = .aptxHD` → stop → новая сессия с aptX HD → streaming; restore не вызывался между ними, наушники не возвращались системе), `testDefaultCodecPrefersLDAC`, `testCodecPickerHiddenForSingleCodec` (логика `availableCodecs`).
- [ ] **Step 2: FAIL → реализовать → PASS.**
- [ ] **Step 3: Проверка на железе (с пользователем):** HUAWEI FreeBuds Pro 4 (сопряжены): включить Hi-Res — сессия логирует список кодеков из GET_CAPABILITIES; если aptX HD объявлен — поток идёт, статус «aptX HD · 48 kHz · 576 kbps», звук чистый; если нет — панель честно пишет, какие кодеки есть (LDAC?), и этот факт идёт в README. XM4: LDAC как раньше, Picker кодека скрыт.
- [ ] **Step 4: README** (кодеки, Авто, частота) и **Commit** `feat: codec selection (LDAC / aptX HD) in app and CLI`.

---

### Task 7: Сглаживание глюка от повторной попытки bluetoothd (спайк)

**Files:**
- Modify: `Sources/BTStream/HBAVDTPSession.m` (опция `startDelayAfterTakeover`, default 0), `Sources/hiresbuddy-cli/main.swift` (`--start-delay`)

- [ ] **Step 1:** Измерить на XM4 три варианта (CLI `system`): START сразу; START через 12 с после takeover (после провала bluetoothd-попытки); START сразу + наш собственный `AVDTP_DISCOVER`-ответ… (нет — только первые два). Критерий: слышен ли глюк на 10–20 с (пользователь) + лог `AVDTP_Connect` bluetoothd.
- [ ] **Step 2:** Если задержка убирает глюк — включить её в приложении с индикацией «Подготовка… 12 с»; если нет — зафиксировать в README и закрыть.
- [ ] **Step 3: Commit** `spike: delay START past bluetoothd's A2DP retry` (или `docs:` если отклонено).

### Task 8: Слежение за системным выводом во время потока

**Files:**
- Modify: `Sources/HiResBuddyCore/OutputDeviceSwitcher.swift` (listener `kAudioHardwarePropertyDefaultOutputDevice` + `kAudioHardwarePropertyDevices`), `SessionController.swift`, `PanelView.swift`
- Test: `Tests/HiResBuddyCoreTests/SessionControllerTests.swift`

**Interfaces:**
- `OutputDeviceSwitcher.onDefaultOutputChanged: ((AudioDeviceID) -> Void)?` и `onDeviceListChanged: (() -> Void)?` (через `AudioDeviceDirectory` seam для тестов).
- `SessionController`: во время `.streaming`, если default output ≠ «HiRes Buddy»: если смена произошла ≤ 2 с после изменения списка устройств (системный «preferred device» при появлении/исчезновении устройства) — вернуть «HiRes Buddy» автоматически и залогировать; иначе считать ручной сменой: `@Published outputDiverted: String?` = имя нового устройства, панель показывает «Вывод переключён на <имя>» с кнопкой «Вернуть в Hi-Res» (вызывает `switchTo(HiRes Buddy)`). Наблюдение на XM4 18.10 09:17: coreaudiod сам переставил default на BuiltInSpeaker во время потока, приложение не заметило, музыка ушла в колонки.

- [ ] **Step 1: Тесты** — `testSystemOutputChangeDuringStreamIsReapplied` (список изменился → через 0.5 с default стал speakers → контроллер вернул HiRes Buddy), `testManualOutputChangeDuringStreamIsSurfaced` (default сменился без изменения списка → `outputDiverted == "MacBook Pro Speakers"`, автоматически не возвращается; `reapplyOutput()` возвращает).
- [ ] **Step 2: FAIL → реализовать → PASS.**
- [ ] **Step 3: Commit** `feat: watch the default output while streaming`.

### Task 9: Авто-битрейт LDAC через Sony ABR (libldac/abr)

**Files:**
- Modify: `Sources/CLDAC` (симлинк `third_party/libldac/abr/src/ldacBT_abr.c`, include-path `abr/inc`), `Sources/LDACEncoder/LDACEncoder.swift` (класс `LDACABR`), `Sources/HiResBuddyCore/Streamer.swift`
- Test: `Tests/LDACEncoderTests/LDACABRTests.swift`, `Tests/HiResBuddyCoreTests/StreamerTests.swift`

**Interfaces:**
- `public final class LDACABR { init(encoder: LDACEncoder, intervalMs: Int = 100) throws; func process(txQueueDepth: Int, enabled: Bool) -> LDACQuality? /* ldac_ABR_Proc; возвращает новый EQMID, если ABR его сменил */; func setThresholds(critical: Int, dangerous: Int, safe: Int) }` — обёртка над `ldac_ABR_get_handle/Init/Proc/set_thresholds/free_handle`.
- `Streamer` в режиме `.auto` при LDAC вызывает `abr.process(txQueueDepth:)` раз в 100 мс на stream-очереди; `txQueueDepth` = число пакетов в нашей очереди отправки + оценка непереданных по backpressure (EAGAIN) — та же величина, что Android отдаёт из TX-очереди A2DP. Самописный `AutoQualityController` остаётся запасным (`qualityMode = .auto` при отсутствии ABR) и источником `LinkSample`.
- Мотивация: это официальный адаптивный алгоритм Sony, тот же, что в Android (`a2dp_vendor_ldac_encoder.cc`), с проверенными порогами; наш контроллер — догадка.

- [ ] **Step 1: Тесты** — `testABRStepsDownWhenQueueDeep` (depth 10 в течение интервала → EQMID вырос), `testABRRecoversWhenQueueEmpty`, Streamer: `testAutoUsesABRForLDAC` (инжекция depth через фейковый sampler).
- [ ] **Step 2: FAIL → реализовать → PASS.** **Step 3: Commit** `feat: Sony LDAC ABR drives Auto quality`.

### Task 10: Измерения вместо ощущений — HCI-дамп и метрики

**Files:**
- Create: `scripts/hci-capture.sh` (включает debug-логирование `com.apple.bluetooth` через `log config`, пишет `log stream --predicate 'subsystem == "com.apple.bluetooth"'` в файл; если установлен PacketLogger из Additional Tools for Xcode — использует его `.pklg`), `scripts/hci-report.py` (парсит лог/pklg → ретрансмиссии, типы пакетов, sniff-переходы, моменты `AVDTP_Connect`/`DISCOVER` bluetoothd, разрывы ACL; при pklg — через `tshark -r … -Y 'avdtp||btl2cap'`), `docs/measurements/README.md`
- Modify: README (раздел «Как снять дамп для баг-репорта»)

- [ ] **Step 1:** Скрипты + отчёт по уже записанным логам (`/tmp/bt*.log` этой сессии как фикстуры в `Tests/Fixtures/hci/`), тест парсера `testHciReportFindsAvdtpRetry`.
- [ ] **Step 2 (с пользователем):** прогон на XM4 на 990 при помехах и на 660: отчёт `docs/measurements/2026-10-xx-xm4.md` — где именно теряется (ретрансмиссии vs наша очередь), и совпадает ли «глюк на 10–20 с» с `AVDTP_Connect` bluetoothd.
- [ ] **Step 3: Commit** `tooling: HCI capture and report`.

### Task 11: Фаззинг и санитайзеры для кода, принимающего чужие байты

**Files:**
- Create: `Tests/Fuzz/` — libFuzzer-таргеты (`swift build -Xswiftc -sanitize=fuzzer` для Swift-парсера `CodecCapabilities`/`HBAVDTP` через C-шим, и `clang -fsanitize=fuzzer,address` для `aptx_hd_encode_block` и `HBAVDTP parseCapabilities`), `scripts/fuzz.sh` (запуск 60 с на таргет), `scripts/test-sanitized.sh` (`swift test -Xswiftc -sanitize=thread` и `address`)
- [ ] **Step 1:** таргеты + 60-секундный прогон каждого; найденные падения → регрессионные тесты с минимизированным входом.
- [ ] **Step 2:** TSan-прогон всего пакета; гонки → исправления.
- [ ] **Step 3: Commit** `test: fuzz targets and sanitizer runs`.

### Task 12: Независимая проверка результата

- [ ] Сверить активный кодек/частоту с тем, что показывает **Sony Sound Connect** (XM4) и **Huawei AI Life** (FreeBuds) во время нашего потока — записать в `docs/measurements/`.
- [ ] Из HCI-дампа (Task 10) извлечь байты SET_CONFIGURATION и сравнить с эталоном Android (`a2dp_vendor_ldac.cc` / `a2dp_vendor_aptx_hd.cc`).
- [ ] Спектрограмма записи с наушника при 96 кГц LDAC (`sox … spectrogram`), если есть измерительный микрофон, иначе отметить как не сделано.

---

## Самопроверка

- Спека: Авто (T3), следование за частотой (T4), aptX HD (T5–T6), мультиустройство/кодек в панели (T1, T6), быстрые отказы и анти-цель (T2), глюк (T7). AVRCP-громкость и Control Center — в этап 3.
- Имена: `CodecKind`, `CodecCapabilities`, `AudioCodec`, `EncodedPacket` (T5) используются в T6; `HBCodecConfig`, `startWithCodec:sampleRateBit:` (T5) — в T6; `tookOver` (T2) — в T2/T6; `QualityMode`, `AutoQualityController.observe` (T3) — в T3/T6; `reconfigureWithSampleRateBit:` (T4).
- Review Focus 1–5 → T6, T3, T4, T2, T2. T8 добавлена по наблюдению на железе 18.10 (default output ушёл в колонки во время потока).
