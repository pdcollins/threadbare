# Security Policy

## Supported Versions

Security fixes are applied to the latest release on `main`:

| Version | Supported |
| ------- | --------- |
| `1.x`   | Yes       |

## Threat Model & Areas of Interest

Because **Threadbare Reader** fetches and renders arbitrary third-party web pages, PDFs, and `.webarchive` bundles linked from Hacker News, we take client-side safety seriously. We especially welcome reports involving:

* HTML sanitization bypasses or unintended JavaScript execution in Clean Reader or offline `.webarchive` mode (`Packages/ArticleArchiver`, `App/Sources/Views/WebArchiveViewer.swift`)
* Path traversal or unsafe filename handling in `ArchiveFileStore`
* Privacy regressions, unexpected third-party network calls, or URL tracker leakage
* Unsafe handling of malformed PDFs, EPUBs, JSON backups, or deep links (`threadbare://`)

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately using **[GitHub Private Vulnerability Reporting](https://github.com/pdcollins/threadbare/security/advisories/new)** on this repository. Include:

1. A clear description of the issue and potential impact
2. Steps to reproduce (or a minimal proof-of-concept HTML/URL payload)
3. The affected app version, iOS version, and device

We aim to acknowledge reports within **72 hours** and coordinate a fix before public disclosure.
