# Osmo Live

Live view pentru DJI Osmo (prima generație) cu Zenmuse X3, pe iPhone (iOS 16+).
Doar primește imaginea (UDT pe UDP 9000, H.264 720p); nu trimite comenzi camerei.

- `Core/`: rețea și împărțirea fluxului H.264 (C++)
- `App/`: aplicația SwiftUI
- `Vendor/udt4/`: UDT 4.11, licență BSD
- `ci/`: cameră simulată și fișier video de test

La fiecare push, GitHub Actions produce `OsmoLive-ipa` (nesemnat, pentru Sideloadly)
și capturi de ecran din simulator.
