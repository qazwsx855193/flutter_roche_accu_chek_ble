# flutter_roche_accu_chek_ble

讀取羅氏 Accu-Chek（智航等）藍牙血糖機的 Flutter 套件，只支援 Android。
A Flutter plugin that reads Roche Accu-Chek Bluetooth glucose meters. Android only.

[中文](#中文) · [English](#english)

> 本專案與羅氏（Roche）無關，也不是醫療器材。讀到的數值請以血糖機上顯示的為準。
> This project is not affiliated with Roche and is not a medical device. The meter's own display is the reference for every reading.

---

## 中文

### 這是什麼

讓 Flutter App 直接用藍牙讀血糖機裡的紀錄，不必經過廠商 App 或 Health Connect。

- 列出手機已配對的藍牙裝置，讓使用者選血糖機（也會顯示使用者在藍牙設定裡取的名字）。
- 讀取血糖機的紀錄：全部、最新一筆、某個編號以後的，或先問總共有幾筆。
- 解析每一筆：血糖值（mg/dL）、量測時間、編號、餐前／餐後／空腹／睡前標記與哪一餐、是否為控制液。
- 選用：血糖機一開始傳送，系統就在背景叫醒 App 讀取（Android 13 以上）。
- **只讀不刪**：只會送出「回報紀錄」的指令，不會刪除或改動血糖機裡的任何資料。

讀到之後怎麼存、怎麼顯示、要不要上傳，由你的 App 決定。

### 支援的血糖機

| 型號 | 狀態 |
| --- | --- |
| Accu-Chek Guide（智航） | ✅ 實測可用：手動讀取、量完自動讀取、餐前餐後與睡前標記 |
| Accu-Chek Guide Me | 🟡 預期可用，未實測。部分地區要另購無線轉接器才有藍牙 |
| Accu-Chek Instant | 🟡 預期可用，未實測 |
| Accu-Chek Aviva Connect | 🟡 預期可用，未實測（已停產） |
| Accu-Chek Performa Connect | 🟡 預期可用，未實測 |
| 沒有藍牙的舊款（Aviva、Performa、Active、Mobile 等） | ❌ 不支援，要用傳輸線或紅外線 |
| Accu-Chek SmartGuide（連續血糖監測） | ❌ 不支援，是另一套協定 |

「預期可用」是指這些型號跟智航一樣用藍牙傳資料給羅氏的 App。歡迎實測後開 issue 回報結果。

### 其他血糖機能不能用

這個套件只照藍牙聯盟的標準「血糖協定」（Bluetooth Glucose Profile）寫，沒有針對羅氏做特別處理。其他廠牌的血糖機只要符合以下條件，也可能可以讀：

1. 用的是低功耗藍牙（Bluetooth LE）。
2. 提供標準的血糖服務 `0x1808`，裡面有：
   - 血糖量測 `0x2A18`（必要）
   - 紀錄存取控制點 RACP `0x2A52`（必要，用來要紀錄）
   - 量測情境 `0x2A34`（選用，餐前餐後標記在這裡）
3. 可以在手機的藍牙設定裡配對。
4. 傳送時會保持連線，直到紀錄傳完。

用私有協定的血糖機讀不到。最快的確認方法：裝[範例 App](#範例-app)，配對後按「Count」。如果出現「This device has no Bluetooth Glucose Profile」，就是不支援。

### 第一次配對（以智航為例）

配對是在**手機的藍牙設定**裡做，不在 App 裡：

1. 血糖機選單 → 設定 → 無線 → 配對 → 配對裝置。螢幕會顯示一組配對碼。
2. 手機的「設定 → 藍牙」，點清單裡的血糖機（名稱像 `meter+12345678`），輸入血糖機螢幕上的配對碼。
3. 之後如果重置過手機藍牙，要先在血糖機的同一個選單「刪除配對」，再重新配對一次。

其他型號的選單不同，請看該型號的說明書。

### 手動讀取

血糖機平常在睡覺，要先讓它**開始傳送**，App 才連得到：

- 剛量完血糖時（血糖機會自動傳送一陣子），或
- 不量也能傳：智航選「我的資料 → 資料傳輸 → 無線傳輸」。

然後在 App 裡呼叫：

```dart
import 'package:ble_glucose/ble_glucose.dart';

// 1. 權限（Android 12 以上會跳出「附近的裝置」權限）
if (!await BleGlucose.requestPermission()) return;

// 2. 選血糖機
final devices = await BleGlucose.bondedDevices();
final meter = devices.first; // 實際上讓使用者選，並把 meter.address 存起來

// 3. 讀取：Racp.all()、Racp.last()、Racp.count()、Racp.fromSequence(n)
final result = await BleGlucose.readRecords(meter.address, Racp.all());

if (result.racpCode == 1 || result.racpCode == 6) {
  // 1 = 傳完了，6 = 沒有紀錄
  for (final m in result.measurements) {
    final ctx = result.contextBySequence[m.sequence];
    print('#${m.sequence} ${m.time} ${m.mgPerDl} mg/dL ${ctx?.meal ?? ''}');
  }
}
```

**只讀新的**：記住讀到的最大編號 `sequence`，下次用 `Racp.fromSequence(last + 1)`。只在 `racpCode` 是 1 或 6（確定傳完）時才更新這個編號。

### 量完自動讀取

需要 Android 13 以上。原理是把血糖機登記成手機的「配套裝置」（Companion Device）：血糖機一開始傳送，系統就叫醒 App，即使 App 沒開、被強制關閉也一樣。

**1. 寫一個背景進入點**（放在 `main.dart`，跟 `main()` 同一層）：

```dart
@pragma('vm:entry-point')
Future<void> bleGlucoseBackground() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final result = await BleGlucose.readRecords(savedAddress, Racp.fromSequence(lastSequence + 1));
    // 存起來、上傳……
  } finally {
    await BleGlucose.backgroundDone(); // 一定要呼叫，背景服務才會結束
  }
}
```

**2. 登記血糖機**（在 App 前景，讓使用者按一個開關之類的）：

```dart
if (await BleGlucose.companionSupported()) {
  // 呼叫前先請使用者讓血糖機開始傳送，系統視窗才找得到它
  final ok = await BleGlucose.associate(meter.address);
}
// 取消：BleGlucose.disassociate(meter.address)
// 查詢：BleGlucose.associations()
```

**3. 血糖機那邊**：要打開血糖機的「量完自動傳送」（智航在無線設定裡）。

**運作方式與限制**
- 系統叫醒 App 後，會開一個短暫的前景服務（通知列顯示「Reading glucose meter」），在獨立的 Flutter 引擎裡執行你的背景進入點。
- 最多跑 3 分鐘；同一次傳送不會重複觸發（結束後 60 秒內不再啟動）。
- 背景進入點裡不能用畫面相關的東西（沒有 `BuildContext`）。

**選用設定**：在你的 App 的 `AndroidManifest.xml` 的 `<application>` 裡加：

```xml
<meta-data android:name="ble_glucose.background_entrypoint" android:value="bleGlucoseBackground" />
<meta-data android:name="ble_glucose.notification_title" android:value="正在讀取血糖機" />
<meta-data android:name="ble_glucose.notification_channel" android:value="血糖機" />
```

### 錯誤

`readRecords` 的結果裡，`error` 是 null 代表正常結束，常見的值：

| `error` | 意思 |
| --- | --- |
| `timeout` | 時間內沒讀完。`services` 是空的話，通常是血糖機沒在傳送 |
| `no_glucose_service` | 這個裝置沒有標準的血糖服務，讀不了 |
| `missing_characteristics` | 有血糖服務，但缺少必要的特性 |
| `disconnected (status …)` | 還沒傳完就斷線 |

呼叫失敗則丟出 `PlatformException`，`code` 可能是 `no_permission`、`bluetooth_off`、`unavailable`（沒有藍牙）、`busy`（已有讀取在進行）、`bad_args`。

### 權限

套件會自動加入：`BLUETOOTH_CONNECT`（Android 12 以上；舊版用 `BLUETOOTH`、`BLUETOOTH_ADMIN`），以及自動讀取需要的配套裝置與前景服務權限。不需要定位權限，也不會掃描附近的裝置。

最低支援 Android 8.0（API 26）；自動讀取需要 Android 13（API 33）。

### 安裝

```yaml
dependencies:
  ble_glucose:
    git:
      url: https://github.com/qazwsx855193/flutter_roche_accu_chek_ble.git
      ref: v0.1.0
```

### 範例 App

`example/` 是一個只有一頁的 App：選血糖機，按「Read all／Read latest／Count」。
沒有開發環境的話，可以到 [Releases](https://github.com/qazwsx855193/flutter_roche_accu_chek_ble/releases) 下載 APK，裝起來試試你的血糖機能不能讀。這個 APK 用開發用的簽章，只供測試。

### 授權

[MIT](LICENSE)

---

## English

### What it does

Lets a Flutter app read a glucose meter's stored records directly over Bluetooth, without the vendor app or Health Connect.

- Lists the phone's paired Bluetooth devices so the user can pick the meter, including the name the user gave it in the Bluetooth settings.
- Reads the meter's records: all, the latest one, everything from a given sequence number, or just the count.
- Parses each reading: glucose in mg/dL, time, sequence number, the before meal / after meal / fasting / bedtime mark and which meal, and whether it was a control-solution test.
- Optional: the system wakes the app in the background to read as soon as the meter starts sending (Android 13+).
- **Read-only**: it only ever sends "report records" requests. It never deletes or changes anything on the meter.

Storing, showing and uploading the readings is up to your app.

### Supported meters

| Model | Status |
| --- | --- |
| Accu-Chek Guide | ✅ Tested: manual read, automatic read after a measurement, meal and bedtime marks |
| Accu-Chek Guide Me | 🟡 Expected to work, not tested. In some regions it needs a separate wireless adapter for Bluetooth |
| Accu-Chek Instant | 🟡 Expected to work, not tested |
| Accu-Chek Aviva Connect | 🟡 Expected to work, not tested (discontinued) |
| Accu-Chek Performa Connect | 🟡 Expected to work, not tested |
| Models without Bluetooth (Aviva, Performa, Active, Mobile, …) | ❌ Not supported: they use a cable or infrared |
| Accu-Chek SmartGuide (CGM) | ❌ Not supported: different protocol |

"Expected to work" means the model sends its data over Bluetooth to Roche's apps, like the Guide. If you try one, please open an issue with the result.

### Other meters

The plugin follows the Bluetooth SIG Glucose Profile and has nothing Roche-specific. A meter from another brand may work if:

1. It uses Bluetooth Low Energy.
2. It offers the standard Glucose service `0x1808` with:
   - Glucose Measurement `0x2A18` (required)
   - Record Access Control Point `0x2A52` (required; used to request records)
   - Glucose Measurement Context `0x2A34` (optional; carries the meal marks)
3. It can be paired in the phone's Bluetooth settings.
4. It stays connected while sending until all records are transferred.

Meters with a proprietary protocol cannot be read. The quickest check: install the [example app](#example-app), pair the meter and tap "Count". "This device has no Bluetooth Glucose Profile" means it is not supported.

### Pairing (Accu-Chek Guide)

Pairing happens in the **phone's Bluetooth settings**, not in the app:

1. On the meter: Settings → Wireless → Pairing → Pair Device. The meter shows a PIN.
2. On the phone: Settings → Bluetooth, tap the meter (named like `meter+12345678`) and enter the PIN from the meter's screen.
3. After resetting the phone's Bluetooth, delete the pairing on the meter in the same menu first, then pair again.

Other models have different menus; see their manuals.

### Manual read

The meter is asleep most of the time. It has to be **sending** for the app to reach it:

- right after a measurement (it sends for a while on its own), or
- without measuring: on the Guide, My Data → Data Transfer → Wireless.

Then:

```dart
import 'package:ble_glucose/ble_glucose.dart';

// 1. Permission (Android 12+ asks for "Nearby devices")
if (!await BleGlucose.requestPermission()) return;

// 2. Pick the meter
final devices = await BleGlucose.bondedDevices();
final meter = devices.first; // let the user choose, and save meter.address

// 3. Read: Racp.all(), Racp.last(), Racp.count(), Racp.fromSequence(n)
final result = await BleGlucose.readRecords(meter.address, Racp.all());

if (result.racpCode == 1 || result.racpCode == 6) {
  // 1 = transfer complete, 6 = no records
  for (final m in result.measurements) {
    final ctx = result.contextBySequence[m.sequence];
    print('#${m.sequence} ${m.time} ${m.mgPerDl} mg/dL ${ctx?.meal ?? ''}');
  }
}
```

**Only new readings**: keep the highest `sequence` you have read and next time request `Racp.fromSequence(last + 1)`. Move it only when `racpCode` is 1 or 6, i.e. the transfer is known to be complete.

### Automatic read after a measurement

Needs Android 13 or later. The meter is registered as a companion device. When it starts sending, the system wakes the app, even if the app is closed or was force-stopped.

**1. Add a background entry point** (top level in `main.dart`, next to `main()`):

```dart
@pragma('vm:entry-point')
Future<void> bleGlucoseBackground() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final result = await BleGlucose.readRecords(savedAddress, Racp.fromSequence(lastSequence + 1));
    // store, upload, …
  } finally {
    await BleGlucose.backgroundDone(); // always call it, so the background service ends
  }
}
```

**2. Register the meter** (in the foreground, e.g. behind a switch):

```dart
if (await BleGlucose.companionSupported()) {
  // Ask the user to make the meter send first: the system dialog only finds it then
  final ok = await BleGlucose.associate(meter.address);
}
// Undo: BleGlucose.disassociate(meter.address)
// List: BleGlucose.associations()
```

**3. On the meter**: turn on its automatic sending after a measurement (on the Guide, in the wireless settings).

**How it runs, and its limits**
- When woken, the plugin starts a short foreground service (notification "Reading glucose meter") and runs your entry point in its own Flutter engine.
- It runs for at most 3 minutes, and one transfer starts it only once (no new start within 60 seconds after it ends).
- The entry point has no UI (no `BuildContext`).

**Optional settings**, in your app's `AndroidManifest.xml` inside `<application>`:

```xml
<meta-data android:name="ble_glucose.background_entrypoint" android:value="bleGlucoseBackground" />
<meta-data android:name="ble_glucose.notification_title" android:value="Reading glucose meter" />
<meta-data android:name="ble_glucose.notification_channel" android:value="Glucose meter" />
```

### Errors

In the result of `readRecords`, `error` is null when the read ended normally. Common values:

| `error` | Meaning |
| --- | --- |
| `timeout` | The read didn't finish in time. With empty `services`, the meter usually wasn't sending |
| `no_glucose_service` | The device has no standard Glucose service and cannot be read |
| `missing_characteristics` | The Glucose service lacks a required characteristic |
| `disconnected (status …)` | The connection dropped before the transfer finished |

Failed calls throw a `PlatformException` with `code` `no_permission`, `bluetooth_off`, `unavailable` (no Bluetooth), `busy` (a read is already running) or `bad_args`.

### Permissions

The plugin adds `BLUETOOTH_CONNECT` (Android 12+; `BLUETOOTH` and `BLUETOOTH_ADMIN` below that) plus the companion-device and foreground-service permissions the automatic read needs. No location permission, and no scanning.

Minimum Android 8.0 (API 26); the automatic read needs Android 13 (API 33).

### Install

```yaml
dependencies:
  ble_glucose:
    git:
      url: https://github.com/qazwsx855193/flutter_roche_accu_chek_ble.git
      ref: v0.1.0
```

### Example app

`example/` is a one-screen app: pick the meter, then tap Read all, Read latest or Count.
Without a development setup, download the APK from [Releases](https://github.com/qazwsx855193/flutter_roche_accu_chek_ble/releases) to check whether your meter can be read. The APK is signed with a development key and is meant for testing only.

### License

[MIT](LICENSE)
