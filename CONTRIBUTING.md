# Contributing to Threadbare Reader

Thank you for your interest in contributing!

## Local Setup (No Private Apple Certificates Required)
1. Install Xcode 27.3+ and `brew install xcodegen swiftlint swiftformat`.
2. Copy `Config/Local.xcconfig.template` to `Config/Local.xcconfig` and set your own Apple ID `DEVELOPMENT_TEAM` and a unique `PRODUCT_BUNDLE_IDENTIFIER`.
3. Run `xcodegen generate && open Threadbare.xcodeproj`.
4. Run `swiftlint lint` before opening a Pull Request.

## License
Contributions are licensed under **MPL-2.0** (see `LICENSE`), ensuring modifications to project source files remain open-source while staying compatible with Apple App Store distribution.
