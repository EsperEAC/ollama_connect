# Ollama WLAN Finder

Flutter app สำหรับค้นหา Ollama server ในเครือข่าย WLAN/LAN เดียวกัน

## วิธีทำงาน

1. อ่าน IPv4 ส่วนตัวของเครื่องที่รันแอป เช่น `192.168.1.45`
2. สร้าง subnet `/24` เช่น `192.168.1.1` ถึง `192.168.1.254`
3. Probe แต่ละ host ที่ `http://<ip>:11434/api/tags`
4. ถ้าตอบ JSON ที่มี `models` จะถือว่าเป็น Ollama server

## เปิด Ollama ให้เครื่องอื่นใน WLAN เห็น

บนเครื่องที่รัน Ollama:

```bash
OLLAMA_HOST=0.0.0.0:11434 ollama serve
```

จากเครื่องอื่นทดสอบ:

```bash
curl http://<OLLAMA_SERVER_IP>:11434/api/tags
```

ถ้าไม่เจอ:
- ตรวจ firewall
- ตรวจว่าอยู่ Wi‑Fi/VLAN เดียวกัน
- ตรวจว่า Ollama bind ที่ `0.0.0.0:11434` หรือ IP LAN จริง
- บาง router เปิด client isolation ทำให้มือถือหาเครื่องอื่นไม่เจอ

## Run

```bash
flutter pub get
flutter run
```

## ไฟล์สำคัญ

- `lib/main.dart` — scanner + UI ทั้งหมด
- `android/app/src/main/AndroidManifest.xml` — internet/network permissions
- `ios/Runner/Info.plist` — local network usage description fragment
- `macos/Runner/DebugProfile.entitlements` — network client entitlement fragment