import json, sys
run, size, date = sys.argv[1], int(sys.argv[2]), sys.argv[3]
base = "https://kolja6662-coder.github.io/kdiag/"
ver = "1.0." + run
name = "K-Диагност"
bt = "Bluetooth нужен, чтобы подключиться к адаптеру ELM327 в машине."
ipa = base + "K-Diagnost.ipa"
app = {
    "name": name, "bundleIdentifier": "com.kdiag.mobile", "developerName": "kolja6662-coder",
    "subtitle": "Диагностика машины через ELM327",
    "localizedDescription": "Диагностика и осмотр машины через адаптер ELM327 по Bluetooth.",
    "iconURL": base + "icon.png", "tintColor": "38BDF8",
    "versions": [{"version": ver, "buildVersion": run, "date": date, "localizedDescription": "Сборка " + run,
                  "downloadURL": ipa, "size": size, "minOSVersion": "15.0"}],
    "version": ver, "versionDate": date, "versionDescription": "Сборка " + run, "downloadURL": ipa, "size": size,
    "appPermissions": {"entitlements": [], "privacy": {
        "NSBluetoothAlwaysUsageDescription": bt, "NSBluetoothPeripheralUsageDescription": bt}},
}
src = {"name": name, "identifier": "io.github.kolja6662-coder.kdiag", "iconURL": base + "icon.png",
       "website": base, "tintColor": "38BDF8", "apps": [app], "news": []}
json.dump(src, open("site/source.json", "w"), ensure_ascii=False, indent=2)
open("site/index.html", "w").write('<meta charset="utf-8">AltStore: ' + base + "source.json")
