# Design decisions

A log of the load-bearing decisions behind `pslr` and *why* they hold — the
context a future change needs before it reverses one of them. The normative
contract is in [PRD.md](./PRD.md); the code map is in
[architecture.md](./architecture.md). Each entry is: **Decision → Context →
Consequences**. Status is `accepted` unless noted.

---

## D1 — A PSL engine separate from URL parsing

**Decision.** `pslr` owns only PSL data, parsing, matching, and queries.
URL parsing lives in `rurl`, which depends on `pslr`.

**Context.** PSL behavior is independently useful and was previously tangled
inside `rurl`, whose matcher omitted the implicit default `*` rule and applied
normalization inconsistently. One correct implementation should serve `rurl` and
any other R package.

**Consequences.** URL-shaped input is rejected by design (D8). The `rurl`
migration is a separate deliverable gated on `pslr` passing its own acceptance
criteria.

---

## D2 — Delegate all host normalization to `punycoder`; implement no IDNA here

**Decision.** All Unicode NFC/case normalization, label validation, and
A-label/U-label conversion is delegated to `punycoder::host_normalize()`.
`pslr` adds only IPv4-literal rejection, the missing-vs-invalid distinction and,
since 1.3.0, the set of characters allowed after normalization.

**Context.** IDNA is intricate and version-sensitive; duplicating it would risk
`pslr` and `punycoder` diverging. The dependency DAG is strict:
`punycoder ← pslr ← rurl`, and `punycoder` must never depend on `pslr`.

**Consequences.** Rule labels and host labels are canonicalized by the *same*
dependency, so comparison is apples-to-apples. The normalizer's profile and
Unicode version become part of result identity (D12) and drive the compatibility
rebuild (D13). Behavior must not depend on `punycoder`'s process-wide `strict`
option, and must be identical with or without the optional `libidn2` backend.
All calls go through `psl_normalize_host()`, which turns the hyphen checks and
STD3 off, as the WHATWG URL Standard does. Without STD3 punycoder also passes
characters such as `/`, `:` or a space that it mapped another character to, so
pslr then allows only `a` to `z`, `0` to `9`, `.`, `-` and `_` (PRD §5.2).
Ref: `R/canonicalize.R`, `R/parser.R:9`.

---

## D3 — Compiled matcher via `cpp11`, no external system library

**Decision.** The prevailing-rule matcher is C++ compiled with `cpp11`
(`src/matcher.cpp`); it requires no external system library.

**Context.** Matching must be fast and vectorized. `punycoder` happens to use
Rcpp, but forcing one binding framework across packages is not a reason to change
either public API.

**Consequences.** The matcher is built once into an immutable, external-pointer
index and reused; matching is proportional to a host's label count, not the total
rule count. C++ sees only canonical ASCII and returns byte offsets so R derives
all strings with one vectorized `substr()` per column (byte offset == char offset
on ASCII). `src/cpp11.cpp` / `R/cpp11.R` are generated — regenerate with
`cpp11::cpp_register()`. Ref: `src/matcher.cpp:31`, `:99`.

---

## D4 — Offline by default; one explicit, hardened network path

**Decision.** Every query works fully offline from the bundled snapshot.
`psl_refresh()` is the *only* code that touches the network, and only when called
explicitly.

**Context.** Reproducibility and CRAN-friendliness require that package load,
examples, tests, and queries never reach the network. Network-first designs fight
reproducibility.

**Consequences.** `psl_refresh()` accepts only an absolute `https` URL, rejects
embedded credentials, refuses a redirect to a non-HTTPS effective URL, caps the
download size, validates before publishing, and commits atomically. The
downloader is an injected seam (`getOption("pslr.transport")`) so CI never
depends on publicsuffix.org. Ref: `R/refresh.R`, `R/http-transport.R`.

---

## D5 — Three-way `section`, defaulting to `"all"`; filter before matching

**Decision.** Every query takes `section = c("all", "icann", "private")`.
Section filtering happens *before* prevailing-rule selection.

**Context.** `"all"` matches mainstream PSL boundary behavior and existing `rurl`
defaults. Keeping ICANN and PRIVATE distinct is a core PSL feature.

**Consequences.** `"private"` does not silently add ICANN rules, so a host
matching no PRIVATE rule falls through to the implicit default (D6) — e.g.
`public_suffix("example.com", section = "private")` returns `"com"` via the
default rule. "Resolve only on an explicit PRIVATE match" requires
`unknown = "na"` as well. Under `"all"`, ICANN wins a cross-section tie
(`src/matcher.cpp`).

---

## D6 — `unknown` policy separate from `invalid`; default `"default"`

**Decision.** Core queries take `unknown = c("default", "na")`, independent of
`invalid`. `"default"` applies the spec's implicit `*` rule.

**Context.** A syntactically valid but unlisted suffix is not malformed input —
conflating "unlisted" with "invalid" would be wrong.

**Consequences.** `is_public_suffix("madeuptld")` is `TRUE` under the default
rule; callers asking whether a suffix is *explicitly present* must pass
`unknown = "na"`. Ref: `R/query.R:102` (the default rule's derived fields are
erased when `unknown = "na"`).

---

## D7 — ASCII output by default

**Decision.** Hostname-shaped outputs take `output = c("ascii", "unicode")`,
defaulting to `"ascii"`.

**Context.** ASCII A-labels are canonical, locale-independent, and safe for
programmatic comparison.

**Consequences.** `"unicode"` decodes through `punycoder` *after* matching.
Rule text returned for auditing is always canonical ASCII with PSL markers
(`*.`, `!`) regardless of `output`. Because decoding is post-match, `output` is
not part of the cache key (D11).

---

## D8 — Strict, policy-driven input validation

**Decision.** URLs, IPv6, canonical dotted-decimal IPv4 literals, and malformed
labels are rejected. `invalid = c("na", "error")` chooses silent typed `NA`
(default) or a hard abort naming the first bad element and its 1-based index.
`NA_character_` is *missing*, not invalid.

**Context.** Many PSL libraries are deliberately lenient; `pslr` targets correct,
auditable boundary handling. The IPv4 predicate is exact — four dot-separated
decimals, no leading zeros except `"0"`, each 0–255 — so `"999.1.1.1"` is *not*
IPv4 and continues through ordinary matching.

**Consequences.** Wrong argument types and non-scalar/unknown option values
always abort — `invalid` never suppresses a programming error (D14). Ref:
`R/canonicalize.R:24`.

---

## D9 — Preserve the terminal-root-dot distinction

**Decision.** One terminal root dot is recorded, removed for matching, and
restored on hostname-shaped outputs. `public_suffix("example.com.")` returns
`"com."`, not `"com"`.

**Context.** This is a PSL-format contract, not something upstream test vectors
cover, so it is a package-specific guarantee with its own direct tests.

**Consequences.** The dot is preserved on `host`, `suffix`, and
`registrable_domain` outputs but not appended to label-only columns
(`domain`, `subdomain`). Dot restoration is post-match, so it is not in the cache
key (D11).

---

## D10 — Session-global active list in v1; public engines added in v1.1

**Decision.** Version 1 shipped one active per-session list, switched by
`psl_use()` / `psl_refresh()`. Version 1.1 retained that default and added
`psl_engine()` plus `engine` on the five query functions for isolated per-call
snapshot selection.

**Context.** A single active matcher keeps the API small and the common case
fast. Multiple simultaneously active lists is a real but deferred need.

**Consequences.** The default engine lives in one atomic slot
(`the_matcher$state`): a complete engine is built *before* a single-assignment
swap, so an interrupt or failed activation never exposes a half-built matcher.
Independent engines do not mutate that slot and each owns its own cache. `rurl`
uses explicit engine ownership rather than global switching for per-request
behavior. Ref: `R/matcher.R:16`, `:126`, `:144`, `:203`.
Status: **accepted; expanded in v1.1.**

---

## D11 — Bounded per-engine columnar cache keyed on host, section and reading only

**Decision.** Each engine owns a bounded cache keyed on canonical host, section
and, since 1.3.0, the reading of a wildcard's parent (D24). Snapshot identity is
implicit in cache ownership. `unknown`, `output`, and terminal-dot restoration
are applied *after* retrieval and are deliberately **excluded** from the key.
Default bound 200,000 entries; eviction is a full flush.

**Context.** The cache must never change a result. Keeping post-match shaping out
of the key means one cached core answer serves every `unknown`/`output`/dot
variant. The store is columnar (a key→index env plus parallel column vectors)
sharing one schema across `cache.R`, `matcher.R`, and `query.R` so they cannot
drift. The bound was raised 50,000 → 200,000 because the columnar store costs
~80 bytes/entry (~16 MB full) and memory scales with live entries; a
200,000-unique re-query drops from ~1.63 s (flush and re-derive) to ~0.83 s (a
true hit, ~2×). `options(pslr.cache = FALSE)` disables it entirely.

**Consequences.** Cache-off output is byte-identical because misses use the same
derivation path. A batch larger than capacity is matched but not cached and no
longer evicts an existing warm set. Full flush was chosen over LRU for
simplicity and predictable memory. Ref: `R/cache.R:48`, `:55`, `:147`;
`R/matcher.R:429`.

---

## D12 — Provenance covers list identity *and* normalization identity

**Decision.** `psl_version()` reports both the list identity (source, path,
retrieved-at, list date, commit, size, `sha256:` checksum) and the normalization
identity (normalizer package + version, profile, Unicode version).

**Context.** A PSL answer depends on *which list* answered and *how the host was
normalized*. Reporting only one makes results non-reproducible. No surveyed PSL
library in any language surfaces both.

**Consequences.** Reproducibility-sensitive workflows pin both `pslr` and
`punycoder` and record `psl_version()`. Unavailable metadata is typed `NA`, not
omitted; the checksum carries its algorithm prefix. Ref: `R/metadata.R:69`.

---

## D13 — In-memory compatibility rebuild on normalizer mismatch

**Decision.** Before activating the shipped generated index, compare its
normalization profile / Unicode version to the runtime `punycoder`. If either
differs, normalize the names of the shipped rules again, from their source
text, before activating.

**Context.** An index canonicalized under one profile must never be matched
against hosts canonicalized under another. The shipped index is a startup
optimization for the bundled list only.

**Consequences.** A profile mismatch adds a one-time cold-activation cost
(reported separately by the benchmark), never a wrong answer. Until 1.3.0 the
rebuild parsed `inst/extdata/*.dat` again; only the names depend on the
normalizer, so that cost over a second a session for the same table. The rebuild does
not alter the shipped source identity or checksum. Cache and custom-path
snapshots are always indexed at activation under the runtime normalizer. Ref:
`R/list-sources.R`.

---

## D14 — Scalar option defaults with strict choice validation

**Decision.** Choice-style public arguments use scalar formal defaults and are
validated by `check_choice()`. Explicit non-scalar or unknown values abort.

**Context.** Version 1 initially used choice-vector formal defaults and
`missing()` to distinguish omission from an explicitly supplied vector. The
scalar-default refactor removed that bookkeeping while preserving its important
property: an explicit non-scalar value (for example
`invalid = c("na", "error")`) never slips through unvalidated.

**Consequences.** Explicit non-scalar or unknown option values always abort, and
`invalid` cannot suppress that. Ref: `R/query.R:18`, `:36`.

---

## D15 — Duplicate policy differs by trust boundary

**Decision.** Exact same-section duplicate rules are **fatal** in the maintainer
build (`mode = "strict"`) but **warn-once-and-dedup** at runtime
(`mode = "lenient"`, refresh / custom path). A name and its own exception
(`foo.com` and `!foo.com`) in one section are fatal everywhere. A wildcard may
stand beside either (`*.foo.com`), without a warning. Cross-section duplicates
are always allowed.

**Context.** Upstream anomalies should be reviewed before a release, but a benign
upstream duplication must not indefinitely block a user's refresh. The published
algorithm answers every host for a name beside its wildcard, and the official list
may hold such a pair, so it loads (#49). `foo.com` with `!foo.com` says both that
the name is a public suffix and that it isn't, which is a mistake in the list.

**Consequences.** The bundled snapshot is built strict; `psl_refresh()` and
`psl_use("path")` run lenient. Section membership is part of rule identity, so the
same rule may legitimately appear once per section. `psl_diff()` joins the rules of
one name in a fixed order, the wildcard last. Ref: `R/duplicates.R`,
`R/diff.R` (`psl_diff_side()`).

---

## D16 — Differential-oracle / byte-identity testing

**Decision.** A checked-in RDS baseline pins outputs across a function × option
matrix over an 80+ host corpus; refactors must reproduce it byte-for-byte.

**Context.** The columnar cache and query rewrites were behavior-preserving by
intent; an oracle turns that intent into an enforced, reviewable guarantee.

**Consequences.** The corpus is authored ASCII-only via `intToUtf8()` so it
regenerates byte-stably. `NEWS.md` entries for those refactors state "the
differential oracle is unchanged." Ref: `tests/testthat/helper-oracle.R`,
`test-oracle.R`. Coverage is 100%, with `src/matcher.cpp:97` excluded via
`// # nocov` (an unreachable gcov epilogue block, not dead code).

---

## D17 — A bundled-snapshot change is a released version

**Decision.** Every change to the bundled PSL data requires a package version
bump and a `NEWS.md` entry recording the old and new upstream commit/checksum.

**Context.** Query results can change with the data alone, even when R and C++
code are unchanged. A data-only refresh may use a patch release when it changes
no API or algorithm.

**Consequences.** No release silently replaces bundled data. `data-raw/update_psl.R`
regenerates all derived artifacts deterministically from a pinned commit and
prints the exact source and checksum; the maintainer reviews the upstream diff
before committing. Ref: `data-raw/update_psl.R`.

---

## D18 — Reverse-label trie matcher: adopted by replacement (sole matcher)

**Decision.** The reverse-label trie **replaces** the hash-set matcher as the
single core matcher. Its bodies now stand behind the canonical registered names
`psl_build_matcher` / `psl_match` (`src/matcher.cpp`); the hash-set
implementation — its `Matcher` struct, `find_section()`, and hash-set bodies —
is deleted, and the prototype's `_trie` registered names are gone. This is
adoption by REPLACEMENT, not a second matcher kept alongside: there is exactly
ONE matcher, so the earlier maintenance objection (two code paths to keep in
lockstep) does not arise. The call was made once, on the evidence below, and is
settled.

**Context.** `bench/trie-vs-hashset.R` builds both matchers from the *same*
bundled rules (10,212 rules) and matches the *same* exactly-unique canonical
corpus (`psl_bench_unique_hosts`), asserting identical `ps_depth` **and** `kind`
across section codes 0/1/2 before trusting any timing — so a broken trie cannot
masquerade as a win. This isolates precisely what a trie changes (direct-match
cost) and mirrors the audit's methodology, which timed the hash-set matcher at
~0.45 s for 100,000 canonical hosts against the 2 s release gate and concluded
"current performance is already adequate." Timings below are relative, not
absolute — a laptop noisier than the maintainer's reference machine — so the
load-bearing figure is the trie/hash **ratio** (same machine, same run), stable
across three repeats.

Median elapsed seconds, section `"all"` (`section_code` 2, the realistic
default), R 4.6.0 on aarch64-apple-darwin23:

| implementation | build_s | match_s (n=100k) | match_s (n=10k) |
|:---------------|--------:|-----------------:|----------------:|
| hash-set | 0.013 | 0.357–0.376 | 0.036–0.038 |
| trie | 0.019 | 0.158–0.166 | 0.016–0.017 |

Headline **trie/hash match-time ratio** (< 1 = trie faster), median of three
runs: **0.44** for `"all"` (~2.25× faster) and **0.56** for `"icann"`
(~1.8× faster). Trie build is ~0.006 s slower — negligible, one-time. The trie
clears the ticket's speed threshold (~1.3–1.5×) decisively.

**Consequences.** The speedup is real, stable, and correctness-verified: the
trie gives ~2.25× faster direct matching under section `"all"` with
byte-identical output, gated by the differential oracle (D16). Adopting it by
replacement — rather than keeping it as a parallel second matcher — is what
answers the earlier maintenance objection: there is one implementation to test
and reason about, not two kept in lockstep, so the complexity cost the raw ratio
had to be weighed against simply does not exist. The direct-match cost remains a
second-order factor in the default cache-served path (D11), so the win is most
visible on cache-cold, large-batch, and cache-disabled workloads; the hash-set
baseline it replaced was already comfortably under the 2 s release gate, so this
is a headroom improvement, not a fix for a hot spot. Now that the cross-check
against a second matcher is gone, the correctness net is the differential
oracle (D16) and the testthat unit tests in `test-query.R` and
`test-matcher.R`, which pin the prevailing-rule cases by value; there is no
separate acceptance tier for the matcher (the Cucumber specs that once restated
some of those cases were retired in PSLR-lohhvukn). Ref: the measurement table
above is the durable evidence; the retired prototype (both matchers side by
side, and the deleted `bench/trie-vs-hashset.R`) lives in the git history of
branch `feature/matcher-trie-prototype`. Status: **accepted.**

---

## D19 — Cache policy: keep the flat bound + full-flush; decline auto-bypass and generational eviction

**Decision.** The bounded columnar cache (D11) keeps its flat capacity and
whole-table eviction. Two behavior-changing ideas floated in the refactoring
audit (§2.5) were evaluated against the benchmark harness and **not adopted**: a
`pslr.cache = "auto"` mode that would bypass the *store* on large mostly-unique
calls, and a two-generation eviction policy replacing the full flush. One
narrow, strictly-beneficial refinement in the same code path **was** adopted: an
oversized batch (unique misses exceeding the whole capacity) no longer evicts
the warm set — it returns before flushing, since it could never be cached
anyway.

**Context.** Both declined ideas are measurement-gated ("adopt only if measured
workloads justify"). The authoritative harness (`bench/benchmark.R`), 200,000
exactly-unique hosts through `registrable_domain()`, median of 5 reps, R 4.6.0
on aarch64-apple-darwin23:

| scenario        | seconds |
|:----------------|--------:|
| cold (cache-on) | 1.103   |
| warm (cache-on) | 0.836   |
| cache-off       | 0.878   |

- **`auto`-bypass.** The store cost on a one-shot 200k-unique batch is
  `cold − cache-off = 0.225 s` (~20 %). But the shipped
  `options(pslr.cache = FALSE)` escape hatch already lets a caller who *knows* a
  batch is one-shot take the cache-off path; an `"auto"` mode would instead have
  to *guess* reuse from batch size, and it guesses wrong for the re-query
  pattern — where warm saves `cold − warm = 0.267 s`. A third public cache mode
  plus a magic size threshold is not justified by a 20 % shave on a sub-second,
  never-reused operation that already has an explicit opt-out.
- **Two-generation eviction.** No measured workload crosses the 200,000-entry
  bound with re-query; the bound was raised 50k→200k (PSLR-ynbfnhkp) precisely to
  keep realistic working sets warm. At the honest ~600 bytes/entry retained-heap
  figure ([benchmarks.md](./benchmarks.md)) a full table is ~113 MB, so raising
  the flat bound — not generational machinery — is the cheap lever if a real
  workload ever needs it. Real LRU/generational structure (a second index,
  promotion/demotion, compaction of the append-only columnar store) is
  unjustified complexity absent that evidence.

The evaluation did surface a genuine wart: `psl_cache_store()` flushed the warm
table even when the incoming batch was itself larger than capacity (`m >
capacity`) — evicting the warm set to store *nothing*. That is pure loss under
any workload, so the store now returns before evicting in that case.

**Consequences.** The cache stays simple: one flat bound, one eviction rule,
one explicit on/off option — no size heuristics, no generations. The manual
`options(pslr.cache = FALSE)` hatch remains the supported lever for one-shot
mostly-unique batches. A warm working set now survives an oversized one-shot
query instead of being flushed for nothing (user-visible; tested in
`test-cache.R`, noted in `NEWS.md`). Both declined ideas can be reopened, but
only against a *measured* real workload that the numbers above do not already
answer. Status: **accepted** (declined the two headline ideas; adopted the
oversized-no-evict refinement).

---

## D20 — Freshness is evidence, not arithmetic: `psl_status()` replaces `psl_outdated()`

**Decision.** `psl_outdated(max_age = 180)` is removed. Freshness is reported by
`psl_status()`, which keeps immutable snapshot identity (a SHA-256 over the
exact source bytes) strictly apart from mutable knowledge about a remote
endpoint (an append-only source-state stream). Snapshot age may *recommend* a
check — the `check_due` state — but only a validated `200` or a usable `304` may
*establish* remote freshness, and only an observed newer list produces
`update_available` (until 1.3.0: any checksum difference; the bundled list and
the official download can never share a checksum, so the upstream commit and
date decide between those two, #10). `psl_refresh()` becomes a conditional revalidation with four
named outcomes, `psl_reminder()` carries the opt-in nudge, `psl_snapshots()`
inventories what is stored, and `psl_cache_prune()` reclaims what nothing
references.

**Context.** `psl_outdated()` answered "is the active list's `list_date` more
than N days old?" and named the answer *outdated*. Those are two different
claims. A list date says nothing about whether upstream has changed: the PSL can
sit unchanged for weeks, and a snapshot refreshed from a source that publishes no
content date has no usable date at all, so the function degraded to `NA` exactly
where it was most needed. A Boolean also has no room for the states that matter
in practice — never checked, checked and confirmed, checked and *found*
different, local state unreadable — so every one of them collapsed into
`TRUE`/`FALSE`/`NA`.

The redesign's normative contract is [PRD](./PRD.md) §7.4–7.5; the code map is
in [architecture.md](./architecture.md) ("The freshness subsystem").

**Consequences.** Breaking: `psl_outdated()` is gone with no deprecation shim,
because a shim would have to keep making the claim the redesign exists to stop
making. `psl_refresh()`'s `activate` and `force` are named-only (D4 still holds:
one explicit network path), and the cache schema of 1.1.1 and earlier is
superseded. It was migrated by the first explicit mutator until D22 ended that.

Costs accepted: more public surface (four freshness functions where there was
one), more persisted state (snapshot store, per-source generations, selections,
locks, a config-side reminder preference), and a status vocabulary users must
learn. In exchange the package stops asserting things it cannot know, gains
polite conditional revalidation the PSL's own guidance asks for, and gains a
stable per-snapshot checksum — the seam a later `psl_diff()` needs to say what
actually changed between two lists.

Two names remain a documented footgun: `psl_cache_prune()` deletes snapshot
files from the disk cache, while the internal `psl_cache_clear()` resets an
engine's in-memory match-result cache (D11) and deletes nothing. Ref:
`R/status.R`, `R/refresh.R`, `R/reminder.R`, `R/snapshots.R`, `R/prune.R`;
PRD §7.4–7.5. Status: **accepted.**

---

## D21 — `\(x)` is house style; `R (>= 4.1.0)` is the price, knowingly paid

**Decision.** `pslr` standardizes on the `\(x)` lambda shorthand and keeps
`Depends: R (>= 4.1.0)` as a deliberate, accepted floor. The alternative —
reverting every `\(x)` to `function(x)` to reclaim `R (>= 4.0.0)` — was
evaluated and **not adopted**. No code changed under this decision:
`DESCRIPTION` already declares `R (>= 4.1.0)` and is untouched.

**Context.** PSLR-wqnvvrch (filed 2026-07-19) asked whether the shorthand was
worth a 4.1.0 floor, counted "7 occurrences" in `R/query.R`, `R/matcher.R` and
`R/parser.R`, and deferred the call to the next modification of those functions.
Four things about that framing no longer hold.

The premise that nothing mandated `\()` was already false when the issue was
filed. [r-conventions.md](./r-conventions.md) §Code style states "`\(x) ...` for
one-line anonymous functions; `function(x) { ... }` otherwise"; `git log -S`
dates that sentence to `4998756` (2026-06-28), which wrote it into `AGENTS.md`
three weeks *before* the issue, and `baf02e2` (2026-08-09) only moved it into
that document. The rule was house style the whole time.

The same section mandates the base pipe: "Base pipe `|>`, never magrittr `%>%`."
`|>` is also R 4.1.0+, so a 4.0.0 floor is fiction the moment anyone follows the
conventions document, independently of the lambda question. `|>` happens to
appear nowhere in `R/` or `tests/` today, which is the only reason the current
floor traces to `\()` alone rather than to two rules at once.

The scale has moved by more than an order of magnitude. Measured 2026-09-05:
`\(` appears **54 times across 15 files in `R/`** and **61 times across 15 files
in `tests/`** — 115 sites in 30 files. The three files the issue named still
hold exactly the 7 sites it counted, so the ticket was accurate about its own
scope and stale about the tree's. A reversion confined to `R/` would advertise a
4.0.0 floor that the suite proving the package correct — 595 `test_that()`
blocks, 1,864 `expect_*()` calls, itself written in `\(x)` — had never once been
run against.

Who the floor excludes is a narrow band. R 4.1.0 shipped 2021-05-18, R 4.0.0 on
2020-04-24; CRAN checks only r-devel, r-release, r-patched and r-oldrel, all far
above 4.0.x. Ubuntu 22.04 LTS ships R 4.1.2 (clears the floor), Ubuntu 20.04 LTS
ships 3.6.3 (fails a 4.0.0 floor too), Debian bookworm ships 4.2.2, current
EPEL 8 ships 4.5.3. The one concrete population inside `[4.0.0, 4.1.0)` is
Debian 11 (bullseye) with stock R 4.0.4, whose ordinary LTS ended 2026-08-31.

The sibling asymmetry — `punycoder` at `R (>= 3.5.0)`, `rurl` at
`R (>= 4.0.0)`, `pslr` at `R (>= 4.1.0)` — is cosmetic in effect: `rurl` imports
`pslr`, so its *effective* floor already resolves to 4.1.0 transitively. A
declared floor is a per-package honesty statement about that package's own
sources, not a portfolio number that must read the same across three
repositories.

The panel split 3–1, and the dissent is on the record. The dissenting voter
ruled for reverting all sites and reclaiming 4.0.0, on two grounds. First,
Debian 11 and ELTS users pinned to R 4.0.4 are a small but *real* beneficiary
population, and an LTS window that closed last week is a weaker argument than it
looks against users who do not move on their vendor's schedule. Second, `rurl`
advertising 4.0.0 while transitively requiring 4.1.0 is substantively
misleading rather than cosmetic — a reader of `rurl`'s `DESCRIPTION` learns
something untrue about what they must have installed. The dissent further
proposed containing the reversion's risk with a replacement-only diff plus an
`R CMD check` run under R 4.0.

It did not carry because the beneficiary population is bounded by a distro band
that is now both narrow and out of support, while the cost is a 115-site
mechanical edit across 30 files plus a standing rule contradicting the
conventions document — and the `|>` mandate would restore the 4.1.0 floor the
first time anyone writes a pipe, spending the whole edit for nothing. The `rurl`
point is granted and is real, but it is `rurl`'s to fix by declaring its own
effective floor, not `pslr`'s to fix by lowering one it honestly needs.

**Consequences.** `\(x)` stays the house lambda, and
[r-conventions.md](./r-conventions.md) §Code style now says *why* the floor
exists instead of leaving it to look incidental. `DESCRIPTION` keeps
`R (>= 4.1.0)` unchanged. PSLR-wqnvvrch's instruction to defer the call "to the
NEXT library modification" is **superseded**: it was written for a 7-site
change, it does not scale to 115, and ruling (a) needs zero code edits, so there
is nothing left to piggyback on. Reopening this requires a named user on a
supported platform inside `[4.0.0, 4.1.0)`, not a preference — and any reopening
must budget for `|>` too, since the two rules imply the same floor. Ref:
[r-conventions.md](./r-conventions.md) §Code style; `DESCRIPTION` `Depends:`.
Status: **accepted** (3–1; the dissent is recorded above).

---

## D22 — The cache format of pslr 1.1.1 and earlier is no longer read

**Decision.** Since 1.3.0 pslr neither reads nor migrates the cache that 1.1.1
and earlier wrote (`current.rds` plus `psl-<hex>.dat`), and it verifies no MD5
checksum. When such a cache is all there is, `psl_use("cache")` and
`psl_diff("bundled", "cache")` fail with a message that says so, and `psl_status("cache")`
is `missing` with the same message. The marker is checked for existence only and
never opened. `psl_cache_prune()` deletes the old files, but only when every
record stream can be read and the selected snapshot verifies.

**Context.** Activation, migration and status each read the old format with
their own checks and disagreed about the same damage. An MD5 identity also could
never equal a SHA-256 one, so status reported an update for identical bytes. A
cache is a copy: one `psl_refresh()` replaces it.

**Consequences.** Breaking for a user who upgrades from 1.1.1 and works offline:
the bundled list still answers every query, but the old cached list is not
available. Pruning is the one place where pslr deletes files a different version
wrote, so it matches exact names (32 or 64 lowercase hex digits), looks only
directly in the cache folder, takes regular files only, and lists every file it
removed. Ref: `R/refresh.R`, `R/prune.R`; PRD §7.4. Status: **accepted**
(2026-12-25, #9).

---

## D23 — A cache in a newer format is reported, never written to

**Decision.** A stored record whose `schema_version` is a whole number above the
one this pslr supports was written by a newer pslr. pslr never replaces such a
record and never appends to its stream. `psl_refresh()` looks at the selection,
at the source it was asked for and at the list that source named last, and stops
before it takes a lock or makes a request, with a `pslr_refresh_schema_error`
that says to update pslr. It looks again under the source lock and under the
publish lock. `psl_use("cache")` and
`psl_diff("bundled", "cache")` give the same message when the newest selection is the newer
one; `psl_status()` reports `unknown` with it; `psl_cache_prune()` deletes
nothing when anything in the cache is in a newer format. A snapshot descriptor
in a newer format is a stored record like the others and gets the same answers. Any other unsupported version is damage, which
a refresh repairs.

**Context.** Two versions of pslr can share one cache, for example from two R
libraries. The store already told the two cases apart, but no caller looked: a
refresh put an old-format record on top of the newer one. No release has changed
a format yet. The rule has to exist before the first change, because installed
versions cannot be fixed afterward.

**Consequences.** One newer record anywhere in a stream is enough to refuse a
write, even below a record this version can read, because appending also trims
the stream from the bottom. So an older pslr cannot refresh a cache once a newer
one has changed its format, and has no way around that but its own update or
another cache folder; the bundled list and `psl_use("path")` keep working. pslr
1.2.2 and earlier do not follow this rule. The reminder preference is
configuration, not cache, and is outside it. Ref: `R/generation-store.R`,
`R/publication.R`, `R/refresh.R`; PRD §9. Status: **accepted** (2026-12-25,
#11, #12).

---

## D24 — `wildcard_parent`: a query argument for the reading of a wildcard's parent

**Decision.** The five query functions take `wildcard_parent = "literal"` or
`"implied"`, as their last argument. `"literal"`, the default, follows the
published text: `*.kobe.jp` says nothing about `kobe.jp`. `"implied"` makes
`kobe.jp` a public suffix too.

**Context.** libpsl, tldts and web browsers use the implied reading, without a
setting; pslr had only the literal one. The names avoid "strict" and "loose",
because the reading called strict elsewhere is the permissive one for cookies.
Only a wildcard's parent can get another answer, which is proved for a model of
the matcher in the lean-proofs repository.

**Consequences.** The choice says how to read a list, as `section` does, so it
belongs to the query and not to the engine: two engines on one list would share
one `psl_identity()` and give different answers, and code that stores answers
under that identity would mix them up. The matcher handles the parent in the last
turn of its loop. It reports it through `ps1_start`, which equals `ps_start` for
an implied parent only, so the result and the cache have no extra column; the
cache key holds the reading (D11). `public_suffix_rule()` got no column for hosts
where the readings differ: it would change that output for everyone, and the help
shows a comparison of two calls instead. Ref: `src/matcher.cpp`, `R/query.R`; PRD
§6.4. Status: **accepted** (2026-12-29, #50).

---

## D25 — A refresh deletes old lists

**Decision.** Since 1.3.0 a successful `psl_refresh()` keeps the 10 newest lists
that nothing refers to and deletes older ones. `keep` changes the number, and
`keep = Inf` deletes none. `psl_cache_prune()` keeps its own default of 1.

**Context.** Until then the cache grew by about 0.36 MB with every new list until
the user pruned it. CRAN's policy asks packages that use `tools::R_user_dir()` to
keep it small and to remove outdated material.

**Consequences.** This deletes files nobody named, so a doubt keeps them. The
clean-up shares `psl_cache_prune()`'s answer to what is referenced, and is
stricter in four ways: a damaged descriptor, a record that this very refresh
repaired, or a link stops it; it deletes only whole lists whose bytes match their
checksum; it spares what a record named before the refresh; and it gives way to
any session that holds the publish lock. A cache folder that is itself a link is
the user's choice of a place, not a doubt. A damaged generation that a newer one
replaced is none either: otherwise one repair would stop the clean-up of a source
that is never refreshed again. It is silent, because a refresh that worked must
not look like one that failed, least of all under `options(warn = 2)`. The cost
is that such a cache grows without a word, until the damage is repaired or the
user prunes; a prune warns about a damaged stream, but not about a link or a
damaged descriptor. It cannot see which list
another session holds in memory. Ref: `R/prune.R`, `R/refresh.R`; PRD §7.4.
Status: **accepted** (2026-12-31, #47).
