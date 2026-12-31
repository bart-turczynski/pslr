# pslr (development version)

The bundled list is newer, so some answers change. pslr is also stricter about
what it calls newer, current or damaged, and `psl_refresh()` now repairs a
damaged cache. Read the first section before you upgrade.

## What can affect your code

* The bundled Public Suffix List moves from upstream `46ae48ce` (2026-09-05) to `fb7b2f6c` (2026-12-23), 10,323 to 10,637 rules. **This changes query results for real domains.** `rurl::get_domain()` and pagerankr's domain filters change with it.
* **Breaking:** a cache last written by pslr 1.1.1 or earlier is no longer read. `psl_refresh()` downloads a current list; after that, `psl_cache_prune()` deletes the old files.
* **Breaking:** a list with a one-label exception rule, such as `!com`, no longer loads. The official list has none.
* **Breaking:** `psl_diff()` refuses a rule table with a rule that ends in a dot (`com.`) or a one-label exception (`!com`), as reading a list file does.
* If your script calls `psl_use("cache")`, run `psl_refresh(force = TRUE)` after you upgrade: your cached list can be older than the bundled one.
* A host with underscores (`a_b.example.com`), or with hyphens anywhere in a label (`r3---sn-x.example.com`), gets an answer instead of `NA` (WHATWG URL Standard). `NA` is no check for registrable names.
* An IPv4 address in full-width digits or with ideographic full stops is `NA`, like the same address in ASCII.
* `psl_use("path")`, `psl_engine("path")` and `psl_diff()` refuse a compressed list file, and one with more than 100,000 lines. The official list has about 17,000.
* `psl_use("cache")` and `psl_diff("bundled", "cache")` stop when the record of the selected list is damaged, instead of using an older list. To repair it, run `psl_refresh()` with the address you used before.
* **Breaking:** a successful `psl_refresh()` now deletes old cached lists. It keeps the 10 newest unreferenced lists and protects lists selected, active in this session or named by a source, including at the start of the refresh. Use `keep = Inf` to keep every list (#47).
* `psl_cache_prune()` also deletes files that pslr 1.1.1 or earlier left; their rows in the result have `NA` as `checksum`.

## New

* `psl_identity()` returns the checksum of the list in use, or of an engine's list, in microseconds, so code that stores answers can notice another list.
* The query functions take `wildcard_parent = "implied"`: `*.kobe.jp` then makes `kobe.jp` a public suffix too, as in browsers. The default, `"literal"`, follows the PSL Format page (#50).
* `psl_cache_prune(keep = Inf)` keeps every snapshot.
* A `punycoder` with other normalization rules than pslr was built with makes a session about 0.1 s slower instead of 2 s.

## Freshness

* `psl_status()` compares the bundled list with a download by upstream commit and date: an identical download is `confirmed_current`, an older one `never_checked`, a damaged one `unknown`; before, all were `update_available`.
* `psl_status()` compares the active list with the source it came from, also after you refresh another source.
* `psl_status()` and `psl_snapshots()` show the `content_date` of downloaded lists.
* `psl_version()$retrieved_at` is the time of the first download of the list, also after `psl_refresh(activate = TRUE)`.
* For a newer list, `psl_status()` and the reminder suggest `psl_refresh(activate = TRUE)` where `psl_use("cache")` would activate another list, and say when to add the address of its source.
* Printing some columns of a `psl_status()` result shows them, instead of stopping with an error. So does printing rows with `NA`.
* `psl_status()` suggests `force = TRUE` when `psl_refresh()` would skip the check because the last one is too recent.
* `psl_reminder()` does not write a new file when nothing changes, and removes old ones.

## Refreshing and the cache

* `psl_refresh()` repairs a cached list whose metadata file is damaged.
* `psl_refresh()` reports a list it cannot save as a `pslr_refresh_publication_error`.
* `psl_refresh()` and `psl_cache_prune()` name a cache folder they cannot write to at once, instead of a busy error after 10 seconds.
* `psl_refresh()` checks the size of a downloaded list more strictly.
* `psl_refresh()` works again after the clock was set back: a last check in the future no longer blocks it.
* `psl_refresh()` ignores an `ETag` without quotes (RFC 9110, 8.8.3), reads a very large `max-age` as the longest wait (RFC 9111, 1.2.2) and handles responses with trailers.
* On every supported version of R, `psl_refresh(url, TRUE)` says that only `url` can go without a name.
* A daily `psl_refresh()` that starts up to an hour early is no longer skipped.
* `psl_refresh()` and `psl_cache_prune()` delete files that an interrupted refresh left behind, once they are 15 minutes old.
* `psl_cache_prune()` warns when it deletes no list because a record is damaged or newer, and says what to repair.
* An error about a busy cache names the lock and says when it expires. A lock that cannot be removed gets its own error, with what to do.
* A computer whose clock is ahead of the file server's no longer takes over a cache lock that is in use.
* A lock that was taken while the clock was ahead no longer blocks the cache until that day.
* An interrupted `psl_refresh()` no longer blocks later refreshes in the same session.
* `psl_refresh(activate = TRUE)` parses a downloaded list once instead of twice.
* `psl_refresh()` and `psl_cache_prune()` stop with a `pslr_refresh_busy` error when another R session took over the cache, as while the computer slept, instead of overwriting newer results.
* `psl_refresh()` stops with a `pslr_refresh_schema_error` when a newer pslr wrote the cache in a format this version cannot read, and changes nothing.
* `psl_use("cache")` stops and keeps the active list when another process deletes files of the cached one meanwhile, instead of activating a list without metadata.
* pslr no longer deletes files in another folder when the name of the cache folder contains `[`, `*` or `?`.
* No error quotes a refused address that may hold a login, such as `user:password@host`, and a cache record with such an address counts as damaged.
* `psl_refresh()` reads the headers of a response in time proportional to their length.
* `psl_reminder()` names `every` in the error when it is above 2147483647 days.

## Queries and list files

* Options such as `section` accept a value that has names or a class; before, such a value could give the answer for another option.
* On every supported version of R, the query functions keep a missing host apart from the host `NA`.
* `suffix_extract()` and `public_suffix_rule()` accept a character matrix.
* An engine that was saved or sent to another R process stops with an error that says how to build it again, also for no hosts.
* A list with `foo.com` and `*.foo.com`, or `!foo.com` and `*.foo.com`, in one section loads (PSL Format page, "Algorithm"); `psl_diff()` shows the two as one row (#49).
* A list file may start with a byte order mark, and a folder given as `path` is refused by name.
* `psl_diff()` names the rows of a rule table that conflict or repeat, and says which argument has a conflict.

## Text encodings

* A host whose text R marks as Latin-1 (see `Encoding()`) gets the same answers as in UTF-8, instead of `NA`.
* On Windows in a C-locale session, a byte that is not valid text makes a host, rule, address or file path invalid; before, the host `b\xb1.de` was read as `b1.de`.
* A list file is read as UTF-8 whatever the `encoding` option says.
* A list file with a zero byte inside a line is refused; before, the rest of that line was dropped, so `foo\0.bar` was the rule `foo`.
* `psl_diff()` and `psl_refresh()` read text without an encoding mark as UTF-8 when it is valid UTF-8, in every session, as queries do.
* `psl_refresh()` refuses an address, or a redirect to one, that is not valid UTF-8 or holds a space of any kind with a `pslr_refresh_url_policy_error`.
* An error about an address, host or rule that is not valid UTF-8 no longer quotes it.

# pslr 1.2.2

* The bundled index is built under `punycoder` 1.3.0, and `Imports:` now requires `punycoder (>= 1.3.0)`, so loading pslr no longer rebuilds it (PSLR-fjkaqckg).
* A v1 cache whose recorded checksum pslr cannot verify, such as `SHA256:nothex`, gets one diagnosis everywhere, and `psl_status("cache")` reports it as `unknown` (PSLR-izeypfus).
* `psl_refresh()` sends an `ETag` back byte for byte, even one that is not valid UTF-8, and a `200` with a new body drops the old body's validator (PSLR-tiugfvxh).
* A cache whose recorded checksum is not valid UTF-8 is read as a malformed checksum instead of failing with an encoding error (PSLR-vqrwsjar).
* `psl_refresh()` reads response headers that are not valid UTF-8, and classes a libcurl failure by curl's error class, not by the host name (PSLR-mlnfdltl).
* A cache checksum spelled in upper or mixed case, such as `SHA256:<hex>`, now reads as that checksum in activation, migration and status (PSLR-nffupurr).
* `psl_refresh()` reports a libcurl failure whose message is not valid UTF-8 as a classed transport error (PSLR-ejksqarh).
* The bundled list loads, and lowercase comparisons hold, under a Turkish or Azerbaijani locale (PSLR-yomylzid).
* New `vignette("comparison")` compares pslr with other PSL libraries (SEOR-kqmqosji).
* `cucumber` is no longer in `Suggests` (PSLR-lohhvukn).

# pslr 1.2.1

* Parsing the Public Suffix List is roughly 7x faster: `read_psl_file()` on the bundled list drops from 11.97s to 1.69s, with byte-identical output (PSLR-ufhllfer).

# pslr 1.2.0

* The bundled Public Suffix List moves from upstream `9186eeed` (2026-06-13) to `46ae48ce` (2026-09-05), 10,212 to 10,323 rules. **This changes query results for real domains** (PSLR-ucvugmsw).
* **Breaking:** `psl_snapshots()`'s `normalization_profile` column is renamed `first_normalization_profile`, the profile its bytes were first published under; `psl_version()` reports the one queries run under (PSLR-girwpagy).
* **Breaking:** `psl_outdated()` is removed; use `psl_status()` for freshness and `psl_reminder()` for a periodic nudge (PSLR-hvjaloik).
* **Breaking:** `psl_refresh()`'s `activate` and `force` are named-only, after `...`; a positional `psl_refresh(url, TRUE)` is now an error (PSLR-nngpirsm).
* **Breaking:** the v1 cache is superseded by a content-addressed snapshot store; the first `psl_refresh()` or `psl_cache_prune()` migrates it, and v1 files are never deleted (PSLR-vlkspnkb).
* New `psl_diff(old, new)` reports rules added, removed or changed between two locally available snapshots, offline and without activating either (PSLR-aeuaykkf).
* New `psl_status()` reports offline the strongest freshness claim the local evidence supports: `confirmed_current`, `check_due`, `update_available`, `never_checked`, `untracked`, `missing` or `unknown` (PSLR-sbuyclkb).
* `psl_refresh()` sends a conditional request and returns a `psl_refresh_result` naming one of `skipped_recently`, `not_modified`, `downloaded_unchanged` or `updated`; failures signal classed errors rooted at `pslr_refresh_error` (PSLR-cldlmtiy).
* `psl_refresh()` sends `If-None-Match` or `If-Modified-Since`, waits at least 24 hours between downloads, and caps responses at 16 MiB; `force = TRUE` skips only the courtesy window (PSLR-nohexwgs).
* `psl_refresh()` accepts only an absolute `https` URL without userinfo, query or fragment, and follows at most five same-origin `https` redirects (PSLR-tvjzlksq).
* Snapshots are identified by SHA-256 of their source bytes and kept until pruned; `digest` moves from `Suggests` to `Imports` (PSLR-vlkspnkb).
* Concurrent refreshes of one source are serialized, and an interrupted or failed refresh leaves the cache, the selected snapshot and the active matcher unchanged (PSLR-owqhbrli).
* A source's `retrieved_at` and `checked_at` no longer move backwards when the system clock does (PSLR-usocggvm).
* New `psl_reminder(enable, every)` sets an opt-in, offline freshness reminder that `library(pslr)` prints at most once per session (PSLR-zfdsaciu).
* New `psl_snapshots()` lists every locally resolvable snapshot with its `integrity`; `verify = TRUE` rehashes the stored bytes (PSLR-umwatxje).
* `psl_cache_prune()` keeps every snapshot that is selected, active or named by a source, plus the `keep` most recently first retrieved, and prunes nothing when state is unreadable (PSLR-kdjvxtpk).
* A fresh install reports the bundled snapshot as `never_checked` instead of `untracked`, since it now records the canonical refresh endpoint (PSLR-jujniexk).
* Queries and reading a PSL source file no longer depend on the session locale; under a non-UTF-8 locale, non-ASCII hosts returned `NA` and the reader truncated the list (PSLR-jzdhhugc).
* Undecodable input is reported as invalid, so `invalid = "na"` returns `NA`, instead of aborting with an internal regex error (PSLR-jzdhhugc).
* Loading pslr no longer warns `strings not representable in native encoding` under a non-UTF-8 locale; non-ASCII results carry UTF-8 marks (PSLR-jzdhhugc).
* `URL` and `BugReports` now name GitLab and the site <https://bart-turczynski.gitlab.io/pslr/>; the GitHub URLs no longer resolve (PSLR-thcaqtnw).
* Security reports now go to the maintainer by email; the GitHub private-reporting channel `SECURITY.md` named no longer resolves (PSLR-cftgnuxo).
* The vignette, README and reference index document freshness, the refresh outcomes, reminders, scheduling `pslr::psl_refresh()` and snapshot pruning (PSLR-hvjaloik).
* `?pslr` now carries a runnable quick tour of the core queries (PSLR-aquayvhw).

# pslr 1.1.1

* `pslr` installs from CRAN alone: `punycoder (>= 1.1.0)` replaces the development `Remotes:` pin, and `punycoder` 1.2.x is supported (PSLR-xwcqnnls).
* A one-shot query with more distinct hosts than the result cache holds no longer flushes the existing cache entries (PSLR-wyvauroc).

# pslr 1.1.0

* The core matcher is a reverse-label trie, roughly halving direct-match time on cache-cold, large-batch and cache-disabled workloads; results are byte-identical (PSLR-rqcslhfc).
* The five query functions gain an optional `engine=` argument to query a specific `psl_engine()` snapshot instead of the session-global list (PSLR-hflrsfgp).
* New `psl_engine()` builds a self-contained, process-local engine from the bundled list or a path, without `psl_use()` (PSLR-ntqoiglh).
* `psl_version()` gains a `url` column: the upstream download URL for the bundled list, `NA` for cache or custom-path sources (PSLR-qcvrfoun).
* `output = "unicode"` decodes each distinct A-label once per call, so batches with repeated hosts are markedly faster (PSLR-cpzrjksw).
* Queries skip a per-call `strsplit()`, and the result cache is pre-sized to a large cold batch instead of rehashing as it fills; results are unchanged (PSLR-gtvggjmd).
* Queries are faster: the result cache is columnar, misses derive strings with vectorized `substr()`, and a warm scalar `registrable_domain()` costs roughly half.
* The default session-cache bound rises from 50,000 to 200,000 entries, about 16 MB when full.
* Rebuilding the list from source is roughly 3x faster; output is byte-identical (PSLR-wanopbqy).
* New `psl_cache_prune()` removes superseded cache snapshots, keeping the active one plus the `keep` most recent (PSLR-nwdejhkf).
* Cache checksums are verified with the algorithm their `sha256:` or `md5:` prefix names, so a cache no longer reads as corrupt on a machine without `digest` (PSLR-mxohlxiq).
* A malformed `current.rds` cache marker raises the cache-corruption error advising `psl_refresh(force = TRUE)` instead of silently reading `NULL` (PSLR-nwdejhkf).
* New `psl_outdated()` reports whether the active snapshot is older than a threshold, 180 days by default, with its age in the `"age_days"` attribute (#62).
* New `options(pslr.cache = FALSE)` disables the session result cache; results are byte-identical, and one-shot batches of mostly unique hosts run faster.

# pslr 1.0.2

* Calls `punycoder::host_normalize()` without the `strict` argument, which the upcoming `punycoder` release removes, so pslr stays installable against it.

# pslr 1.0.1

Launch-readiness audit follow-ups (no API changes).

* `suffix_extract(output = "unicode")` reports an absent subdomain as `""`, not `NA`, as `"ascii"` output does.
* Choice-style option arguments such as `section` and `invalid` abort on a non-scalar value instead of silently using the first choice.
* A corrupt `current.rds` cache marker no longer leaks a raw `readRDS()` error: `psl_refresh(force = TRUE)` republishes, and `psl_use("cache")` reports cache corruption.
* PSL sources with a repeated ICANN or PRIVATE section are rejected.
* A zero-length non-character `domain`, such as `NULL`, aborts with the documented type error; `character(0)` still returns a zero-length result.

# pslr 1.0.0

First public release: a spec-complete Public Suffix List engine for R.

* Bundles the Public Suffix List pinned to upstream commit `9186eee` (2026-06-13), with generation metadata and MPL-2.0 data licensing separate from the MIT code.
* Query API: `public_suffix()`, `registrable_domain()`, `is_public_suffix()`, `suffix_extract()` and `public_suffix_rule()`, vectorized, NA-safe, canonicalized through `punycoder`, with a bounded session cache.
* `psl_refresh()` is the only network path: https-only, size-capped, validated, throttled to once a day, and atomically published, never replacing a valid cache after a failure.
* `psl_use()` switches the active list between the bundled snapshot, the cache and a custom path; `psl_version()` and `psl_rules()` report the active list.
* A repeated host costs one `punycoder` normalization and one matcher call.
