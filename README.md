# Osmo Live

Live view pentru DJI Osmo (prima generație) cu Zenmuse X3, pe iPhone (iOS 16+).
Imagine: UDT pe UDP 9000, H.264 720p. Control: DUML pe TCP 5678, doar comenzile din lista
permisă din `Core/osmo_control.cpp` (fără Wi-Fi, firmware sau formatarea cardului).

- `Core/`: rețea, împărțirea fluxului H.264, control cameră și gimbal (C++)
- `App/`: aplicația SwiftUI
- `Vendor/udt4/`: UDT 4.11, licență BSD
- `ci/`: cameră și mâner simulate și fișier video de test

Compilarea se pornește manual din Codemagic (sau GitHub Actions) și produce `OsmoLive.ipa` (nesemnat, pentru Sideloadly)
și capturi de ecran din simulator.
