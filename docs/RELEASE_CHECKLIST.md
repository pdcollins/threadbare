# App Store & GitHub Release Checklist (2026–2027)

- [ ] **Xcode & SDK:** Built with **Xcode 27.3+** (iOS 27.3 SDK) ahead of Apple's **April 2027** iOS 27 SDK & iPhone Duo screenshot mandate.
- [ ] **iPhone Duo QA:** Run Xcode 27's resizability skill ("get my app ready for iPhone Duo"), verify folded 5.4" outer display, unfolded 7.6" inner display, book-pose Article + Comments split, Split View multitasking, and VoiceOver `"Top-Level Comments"` rotor on device.
- [ ] **Privacy Audit:** Verify `PrivacyInfo.xcprivacy` merged report in Xcode Organizer matches App Store Connect's **"Data Not Collected"** Privacy Nutrition Label.
- [ ] **Legal & Store Metadata:** Host `docs/PRIVACY_POLICY.md` on GitHub Pages, complete EU Digital Services Act (DSA) non-trader/trader declaration in App Store Connect, and verify Age Rating (UGC/unrestricted web access).
- [ ] **Release Pipeline:** Tag `v1.0.0-beta.1` → Xcode Cloud / TestFlight verification → tag `v1.0.0` → publish GitHub Release → submit identical build for App Review.
