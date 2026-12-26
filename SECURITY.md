# Security Policy

## Supported versions

Security fixes are made against the latest released version of `pslr` and the
development version on `main`. Please upgrade to the latest release before you
report.

| Version                        | Supported          |
| ------------------------------ | ------------------ |
| Latest release                 | :white_check_mark: |
| Development version (`main`)   | :white_check_mark: |
| Older releases                 | :x:                |

## Reporting a vulnerability

**Please do not report security vulnerabilities through public issues.**

Preferred channel — **email the maintainer at bartek@turczynski.pl.**

Alternatively, open a **confidential issue** on the GitLab project:

1. Go to [Issues](https://gitlab.com/bart-turczynski/pslr/-/work_items) and click
   **New issue**.
2. Tick **This issue is confidential** before submitting.

A confidential issue is visible only to you, its assignees and the project
members whose role lets them see confidential issues.

Email is listed first deliberately: it works whether or not you have a GitLab
account, and it is the channel the maintainer monitors.

Do not include secrets, credentials, tokens, or private customer data in a
report, an issue, a merge request or a log. A reproduction against a server
you control, or a loopback server under a test policy, is enough.

## What to expect

- We aim to acknowledge a report within **7 days**.
- We will investigate, work on a fix, and coordinate disclosure with you.
- We are happy to credit reporters in the release notes unless you prefer to
  remain anonymous.

## Scope

`pslr` is a C++ and R library for matching domain names against the Mozilla
Public Suffix List. These parts read data that others control, so a fault in
any of them is in scope:

- **Queries:** untrusted host strings, their normalization, and the C++ matcher
  (buffer handling, UTF-8 processing, and trie traversal).
- **`psl_refresh()`:** the only function that uses the network, and only when
  you call it. It downloads over HTTPS and follows redirects to the same
  origin.
- **List files:** a downloaded list, or one you name with `path`, is read and
  checked before use.
- **The cache:** lists, records and locks in your user folder, which several R
  sessions can share.

`pslr` handles no credentials and refuses an address that holds a login.
