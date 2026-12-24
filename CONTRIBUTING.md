# Contributing to Threadbare Reader

Thank you for your interest in contributing to **Threadbare Reader**!

## Local Setup (No Private Apple Certificates Required)
1. Install **Xcode 27.3+** and CLI tools:
   ```bash
   brew install xcodegen swiftlint
   ```
2. Copy the local signing template (gitignored) and set your own `DEVELOPMENT_TEAM` and a unique `PRODUCT_BUNDLE_IDENTIFIER`:
   ```bash
   cp Config/Local.xcconfig.template Config/Local.xcconfig
   ```
3. Generate and open the Xcode project:
   ```bash
   xcodegen generate
   open Threadbare.xcodeproj
   ```
4. Before opening a Pull Request, verify strict linting and unit tests pass:
   ```bash
   swiftlint lint --strict
   ```

## Guidelines
- Keep third-party tracking, analytics, and ad SDKs at **zero** to preserve the app's **Data Not Collected** privacy guarantee.
- Never commit `Config/Local.xcconfig`, certificates, or personal bundle identifiers.
- Respect both **iPhone Duo** (`!isStandardCompactPhone`) and **standard iPhone** (`isStandardCompactPhone`) layouts when modifying navigation or toolbars.

## License
Contributions are licensed under the **Mozilla Public License Version 2.0 (MPL-2.0)** (see [LICENSE](LICENSE)).
