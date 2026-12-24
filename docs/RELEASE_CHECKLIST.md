# App Store & GitHub Release Checklist (2026–2027)

- [ ] **Xcode & SDK:** Built with **Xcode 27.3+** (iOS 27.3 SDK, iPhone / iPhone Duo only via `TARGETED_DEVICE_FAMILY = 1`) ahead of Apple's **April 2027** iOS 27 SDK & iPhone Duo screenshot mandate.
- [ ] **CI & Quality Gates:** Verify `swiftlint lint --strict` passes with 0 violations and all 5 Swift package test suites (`HNCore`, `OfflineStorage`, `ExportKit`, `AudioReader`, `ArticleArchiver`) pass.
- [ ] **iPhone & iPhone Duo QA:** Run Xcode 27's resizability skill ("get my app ready for iPhone Duo"), verify standard iPhone compact layout, folded 5.4" outer display, unfolded 7.6" inner display, book-pose Article + Comments split, bundled typography fonts (`Atkinson Hyperlegible`, `OpenDyslexic`, `Lexend`), and VoiceOver `"Top-Level Comments"` rotor on device.
- [ ] **Privacy Audit:** Verify `PrivacyInfo.xcprivacy` merged report in Xcode Organizer matches App Store Connect's **"Data Not Collected"** Privacy Nutrition Label.
- [ ] **Legal & Store Metadata:** Verify public GitHub URLs (`https://github.com/pdcollins/threadbare/blob/main/docs/PRIVACY_POLICY.md`, Issues support URL, and repo URL) are publicly accessible, complete EU Digital Services Act (DSA) non-trader/trader declaration in App Store Connect, and verify Age Rating (**Unrestricted Web Access: Yes**).
- [ ] **Release Pipeline:** Merge release branch into `main` → tag `v1.0.0-beta.1` → TestFlight verification → tag `v1.0.0` → publish GitHub Release → submit identical build for App Review.
