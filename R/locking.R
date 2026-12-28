# Advisory cross-process locks (freshness v2).
#
# Two lock kinds coordinate the freshness subsystem:
#
#   * one lock per normalized source (`<stream name>.lock`), held across the
#     whole refresh of that source -- state read, network work, publication --
#     so two processes never race the same endpoint; and
#   * one publish lock (`publish.lock`), held only for the short publication,
#     compaction, and pruning phases that touch shared cache state.
#
# The normative order is source lock, then publish lock, never the reverse.
# Different sources may therefore do network work concurrently while their
# publication phases serialize, and pruning -- which takes only the publish
# lock -- can never wait on a source lock while holding it. The order is
# enforced in-process by `psl_lock_guard_order()`, so an ordering mistake is a
# deterministic error instead of an occasional cross-process deadlock.
#
# The primitive is `dir.create()`: creating a directory is an atomic
# exclusive-create on both POSIX and Windows, needs no extra dependency, and
# fails cleanly when the name already exists. Locks are advisory -- nothing
# stops a foreign process from writing the cache -- have a bounded wait, and a
# lock artifact left behind by a crashed process does not by itself imply
# ownership: an artifact whose recorded mtime is older than the staleness
# horizon may be reclaimed once, after which the ordinary exclusive create
# decides the winner. The age is the difference to a folder created just now in
# the same place, so that a file server's clock is compared with itself (#43).
#
# A holder that was only suspended, by a sleeping laptop for example, cannot
# know that its lock was reclaimed. So each holder puts a file with a random
# name, its token, into the lock folder (#23):
#
#   * holding a lock means that the token is still there, which is checked
#     before every publication and deletion (`psl_lock_assert_owned()`), except
#     that a stream is trimmed below a number that only ever grows; and
#   * a lock is only ever removed by deleting its token first. Only one session
#     can succeed in that, and one that expected another token never does.
#
# A lock without a token belongs to pslr 1.2.2 or earlier, or to a session that
# stopped between creating the folder and the token. It counts as held until it
# is stale. An older pslr in turn sees a folder and respects it, until the folder
# is stale by the clock of its own computer.
#
# What is left: a session suspended between its last check and the write or
# deletion right after it, for longer than the staleness horizon. For a write,
# `psl_store_claim()` catches that too when another session published in
# between, but not when it only pruned; the session then reports a lost lock,
# and the next refresh repairs the reference. A lock of an older pslr, which
# writes no token, is not recognized in two short moments: before that pslr has
# put its note into the folder, and between the check of a stale lock's age and
# its removal.

# ---------------------------------------------------------------------------
# Seams
# ---------------------------------------------------------------------------

# Directory holding every lock artifact.
psl_lock_dir <- function() file.path(psl_cache_dir(), "locks")

# Path of one named lock. Names are stream names or "publish", never raw URLs.
psl_lock_path <- function(name) {
  file.path(psl_lock_dir(), paste0(name, ".lock"))
}

# Lock name for one normalized source URL: the same digest the source-state
# stream directory uses, so a lock listing leaks no source URL either.
psl_source_lock_name <- function(normalized_url) {
  psl_source_stream_name(normalized_url)
}

# Name of the single cross-source publication lock.
psl_publish_lock_name <- "publish"

# Bounded wait, in seconds, before an acquisition gives up and reports busy.
psl_lock_timeout <- function() getOption("pslr.lock_timeout", 10)

# Delay between acquisition attempts, in seconds.
psl_lock_retry_interval <- function() {
  getOption("pslr.lock_retry_interval", 0.05)
}

# Age, in seconds, past which a lock artifact is treated as debris from a
# crashed process rather than as evidence of a live holder.
psl_lock_stale_after <- function() getOption("pslr.lock_stale_seconds", 900)

# Injectable clock and sleep. Tests drive the bounded wait with a fake clock so
# a contention test costs no wall time; production uses the real ones.
psl_now <- function() {
  clock <- getOption("pslr.clock", Sys.time)
  now <- clock()
  if (!inherits(now, "POSIXt")) {
    stop("`pslr.clock` must return a POSIXct time.", call. = FALSE)
  }
  now
}

psl_lock_sleep <- function(seconds) {
  sleeper <- getOption("pslr.lock_sleep", Sys.sleep)
  sleeper(seconds)
  invisible(NULL)
}

# The single "can I take this artifact right now?" decision, isolated so tests
# can simulate a foreign holder without a second R process. Returns TRUE when
# this process now owns `path`.
psl_lock_try_create <- function(path) {
  override <- getOption("pslr.lock_try_create", NULL)
  if (is.function(override)) {
    return(isTRUE(override(path)))
  }
  # `dir.create()` warns when the directory exists; a busy lock is ordinary
  # control flow here, not a condition worth surfacing.
  isTRUE(suppressWarnings(dir.create(path, recursive = FALSE)))
}

# ---------------------------------------------------------------------------
# In-process registry and ordering guard
# ---------------------------------------------------------------------------

# Locks this process currently holds, most recently acquired last.
psl_lock_state <- new.env(parent = emptyenv())
psl_lock_state$held <- character()
# Path of the token file of each held lock, by lock name.
psl_lock_state$proof <- character()

psl_locks_held <- function() psl_lock_state$held

psl_lock_is_held <- function(name) name %in% psl_lock_state$held

# Refuse an acquisition that would violate the normative order or re-enter a
# lock this process already holds. Both are internal bugs: re-entering an
# advisory lock would release it early on the inner exit, and taking a source
# lock under the publish lock is the deadlock-forming order.
psl_lock_guard_order <- function(name) {
  if (psl_lock_is_held(name)) {
    stop(
      sprintf("Lock \"%s\" is already held by this process.", name),
      call. = FALSE
    )
  }
  publish_held <- psl_lock_is_held(psl_publish_lock_name)
  if (publish_held && !identical(name, psl_publish_lock_name)) {
    stop(
      sprintf(
        paste0(
          "Lock order violation: cannot acquire source lock \"%s\" while ",
          "holding the publish lock. The order is source lock, then publish ",
          "lock."
        ),
        name
      ),
      call. = FALSE
    )
  }
  invisible(NULL)
}

# Is the lock still the one this process took?
psl_lock_is_owned <- function(name) {
  psl_lock_is_held(name) && file.exists(psl_lock_state$proof[[name]])
}

# Stop when another session has taken over any lock this process holds.
psl_lock_assert_owned <- function() {
  for (name in psl_lock_state$held) {
    if (!psl_lock_is_owned(name)) {
      stop(psl_lock_lost_condition(name))
    }
  }
  invisible(NULL)
}

# Assert that a publication step runs under the lock it requires, and that this
# process still owns every lock it took.
psl_lock_assert_held <- function(name, what) {
  if (!psl_lock_is_held(name)) {
    stop(
      sprintf("%s requires the \"%s\" lock.", what, name),
      call. = FALSE
    )
  }
  psl_lock_assert_owned()
}

# ---------------------------------------------------------------------------
# Busy condition
# ---------------------------------------------------------------------------

# A bounded wait that expired. Classed so a caller can distinguish "another
# process is working on this source" from a real failure and, per the failure
# matrix, make no request at all.
psl_lock_busy_condition <- function(name, timeout) {
  errorCondition(
    sprintf(
      paste0(
        "Timed out after %s seconds waiting for the lock %s. Another R ",
        "session is using the pslr cache. If that session has ended, its lock ",
        "expires %s minutes after it was taken."
      ),
      format(timeout),
      psl_lock_path(name),
      format(ceiling(psl_lock_stale_after() / 60))
    ),
    lock = name,
    timeout = timeout,
    class = c("pslr_lock_busy", "pslr_busy_error")
  )
}

# A lock that another session took over while this one held it. Also busy: the
# other session is, or was, working on the same thing, and a retry helps.
psl_lock_lost_condition <- function(name) {
  errorCondition(
    sprintf(
      paste0(
        "This session no longer holds the \"%s\" lock: it was suspended or ",
        "took too long, and another session may have taken over. Try again."
      ),
      name
    ),
    lock = name,
    timeout = NA_real_,
    class = c("pslr_lock_lost", "pslr_lock_busy", "pslr_busy_error")
  )
}

# A lock nobody can get, however long they wait.
psl_lock_unavailable_condition <- function(...) {
  errorCondition(sprintf(...), class = "pslr_lock_unavailable")
}

# ---------------------------------------------------------------------------
# A cache folder that cannot hold a lock
# ---------------------------------------------------------------------------

# Create one folder and the folders above it. Returns why that failed, as R
# words it, or NULL. `dir.create(recursive = TRUE)` is not used because it goes
# on after a parent on a read-only disk and then names the wrong reason, and
# because it stops on an unmarked UTF-8 path in an EUC-JP session. On Windows
# and in R 4.1, dirname() stops there too, so no such folder works.
psl_dir_create_problem <- function(path) {
  parent <- dirname(path)
  # The root of a Windows drive that does not exist is its own parent.
  if (!dir.exists(parent) && !identical(parent, path)) {
    problem <- psl_dir_create_problem(parent)
    if (!is.null(problem)) {
      return(problem)
    }
  }
  problem <- tryCatch(
    if (!dir.create(path)) "the folder cannot be created",
    warning = conditionMessage
  )
  # Another process may have created it at the same moment.
  if (dir.exists(path)) NULL else problem
}

# The time by the clock that dates the files of the cache: a file server's, if
# the cache is on one. NA when no folder can be created.
psl_lock_dir_now <- function() {
  probe <- tempfile("probe-", tmpdir = psl_lock_dir())
  on.exit(psl_lock_delete_folder(probe), add = TRUE)
  suppressWarnings(dir.create(probe))
  file.mtime(probe)
}

# Why no lock can be created here at all, or NULL when one can. This asks with a
# name of its own, so another process that takes or releases the lock at the
# same moment cannot be mistaken for a folder that cannot be written.
psl_lock_dir_problem <- function() {
  if (!dir.exists(psl_lock_dir())) {
    problem <- psl_dir_create_problem(psl_lock_dir())
    if (!is.null(problem)) {
      return(problem)
    }
  }
  probe <- tempfile("probe-", tmpdir = psl_lock_dir())
  on.exit(
    {
      psl_unlink(file.path(probe, "file"))
      psl_lock_delete_folder(probe)
    },
    add = TRUE
  )
  problem <- psl_dir_create_problem(probe)
  if (!is.null(problem)) {
    return(problem)
  }
  tryCatch(
    if (!file.create(file.path(probe, "file"))) "a file cannot be created",
    warning = conditionMessage
  )
}

# Fail at once, with the real reason, when waiting for a lock cannot help.
psl_lock_require_dir <- function() {
  problem <- psl_lock_dir_problem()
  if (!is.null(problem)) {
    stop(psl_lock_unavailable_condition(
      "The pslr cache in %s cannot be written: %s.",
      psl_cache_dir(),
      problem
    ))
  }
  invisible(NULL)
}

# ---------------------------------------------------------------------------
# Acquire and release
# ---------------------------------------------------------------------------

# A file name no other session uses. `tempfile()` leaves the random numbers of
# the user's session alone, and the rest tells computers apart that share a
# cache folder.
psl_lock_new_token <- function() {
  id <- list(Sys.info()[["nodename"]], Sys.getpid(), Sys.time(), tempfile())
  paste0("token-", digest::digest(id, algo = "md5"))
}

psl_lock_token_regex <- "^token-[0-9a-f]{32}$"

# The tokens in a lock folder: one, or none in the cases named at the top.
psl_lock_tokens <- function(path) {
  list.files(path, pattern = psl_lock_token_regex)
}

# Put this session's token into the folder it just created. Returns the token,
# or NULL when the lock is not ours after all: another session can have replaced
# the folder since, because it was still removing an older lock of this name or
# because this one was suspended right here. Then the folder holds another
# token, unless ours was first, or the note of an older pslr. So at most one
# session stays.
psl_lock_sign <- function(path) {
  file <- file.path(path, psl_lock_new_token())
  signed <- suppressWarnings(file.create(file))
  ours <- identical(psl_lock_tokens(path), basename(file)) &&
    !file.exists(file.path(path, psl_lock_note))
  if (signed && ours) {
    return(basename(file))
  }
  if (signed) {
    psl_lock_delete(file)
  }
  psl_lock_delete_folder(path)
  NULL
}

# Remove the lock folder that was signed with `tokens`, and no other. Returns
# TRUE when it is gone.
#
# Deleting the token comes last but one, so that all that follows it is deleting
# an empty folder, which fails when another session has put anything in it. What
# is deleted before it is a note that a lock with a token does not depend on.
#
# Only what pslr writes is deleted, by name and never recursively. Where the
# lock is a link, looking inside would show the files of another folder, so only
# the link goes. Another session can put its own lock there meanwhile, and that
# call does not delete a folder with a token in it. On Windows only `unlink()`
# deletes a link to a folder; it does not follow one.
psl_lock_remove <- function(path, tokens) {
  if (psl_lock_is_link(path)) {
    psl_lock_delete(path)
    if (.Platform$OS.type == "windows" && psl_lock_is_link(path)) {
      psl_unlink(path, recursive = TRUE)
    }
    return(!psl_lock_is_link(path))
  }
  if (!all(tokens %in% list.files(path))) {
    return(FALSE)
  }
  psl_unlink(file.path(path, psl_lock_note))
  for (token in tokens) {
    if (!psl_lock_delete(file.path(path, token))) {
      return(FALSE)
    }
  }
  psl_lock_delete_folder(path)
}

# Is the lock a link? Only Windows needs the comparison of paths, and only there
# may it decide: a live lock that is taken for a link would be deleted whole.
psl_lock_is_link <- function(path) {
  psl_lock_is_symlink(path) ||
    (.Platform$OS.type == "windows" && file.exists(path) && psl_is_link(path))
}

# `Sys.readlink()` is `NA` where there is nothing, and "" on Windows.
psl_lock_is_symlink <- function(path) {
  target <- Sys.readlink(path)
  !is.na(target) && nzchar(target)
}

# Delete a lock folder if it is empty. Returns TRUE when it is gone.
psl_lock_delete_folder <- function(path) {
  psl_lock_delete(path)
  # The call above deletes no folder on Windows, where only this check is left.
  if (.Platform$OS.type == "windows") {
    present <- list.files(path, all.files = TRUE, no.. = TRUE)
    if (!length(present)) {
      psl_unlink(path, recursive = TRUE)
    }
  }
  !dir.exists(path)
}

# Delete one file or empty folder. TRUE for the one session that did it.
psl_lock_delete <- function(path) suppressWarnings(file.remove(path))

# Name of the note about the holder that pslr 1.2.2 and earlier write right
# after they create the folder. This version writes none.
psl_lock_note <- "owner.rds"

# Age of an existing lock artifact in seconds, or NA when it cannot be read.
psl_lock_age <- function(path) {
  as.numeric(difftime(psl_lock_dir_now(), file.mtime(path), units = "secs"))
}

# Too old, or dated so far in the future that the clock was wrong when it was
# taken: such a lock would hold until that day comes.
psl_lock_is_stale <- function(path) {
  age <- psl_lock_age(path)
  !is.na(age) && abs(age) >= psl_lock_stale_after()
}

# Drop a lock artifact that is older than the staleness horizon. Returns TRUE
# when something was removed, so the caller retries the ordinary exclusive
# create rather than assuming it now owns the lock.
psl_lock_reclaim_stale <- function(path) {
  # Nobody holds a lock that is a link, and its age would be that of what it
  # points to.
  if (psl_lock_is_symlink(path)) {
    return(psl_lock_remove(path, character()))
  }
  # Before the age: a lock that is replaced after this has another token, and
  # one that was replaced before it is not old.
  tokens <- psl_lock_tokens(path)
  if (!psl_lock_is_stale(path)) {
    return(FALSE)
  }
  psl_lock_refuse_foreign(path)
  psl_lock_remove(path, tokens)
}

# Stop at a stale lock with files in it that pslr did not write. They are not
# pslr's to delete, and the lock would stay busy for ever without a word.
psl_lock_refuse_foreign <- function(path) {
  if (psl_lock_is_link(path)) {
    return(invisible(NULL))
  }
  present <- list.files(path, all.files = TRUE, no.. = TRUE)
  ours <- (grepl(psl_lock_token_regex, present) | present == psl_lock_note) &
    !dir.exists(file.path(path, present))
  if (!all(ours)) {
    stop(psl_lock_unavailable_condition(
      paste0(
        "The lock folder %s holds something pslr did not write: %s. Move what ",
        "you want to keep, delete that folder, and try again."
      ),
      path,
      present[!ours][1L]
    ))
  }
  invisible(NULL)
}

# Stop at the end of a wait when waiting longer would not have helped: the lock
# is still there although it is stale, because the folder of a session that
# ended cannot be deleted, or its name belongs to a link that leads nowhere. R
# does not recognize such a link on Windows.
psl_lock_refuse_stuck <- function(path) {
  absent <- !file.exists(path)
  taken <- basename(path) %in% list.files(dirname(path), all.files = TRUE)
  dangling <- absent && taken && !file.exists(path)
  if (dangling || psl_lock_is_stale(path)) {
    stop(psl_lock_unavailable_condition(
      paste0(
        "The lock %s is left over from a session that ended, and pslr cannot ",
        "delete it. Delete it and try again."
      ),
      path
    ))
  }
  invisible(NULL)
}

# Create and sign one lock folder. Returns the lock handle, or NULL.
psl_lock_try_take <- function(name, path) {
  token <- if (psl_lock_try_create(path)) psl_lock_sign(path)
  if (is.null(token)) {
    return(NULL)
  }
  lock <- structure(
    list(name = name, path = path, token = token),
    class = "psl_lock"
  )
  # An interrupt before the caller has the handle would leave the lock held for
  # the rest of the session.
  taken <- FALSE
  on.exit(if (!taken) psl_lock_release(lock), add = TRUE)
  psl_lock_state$held <- c(psl_lock_state$held, name)
  psl_lock_state$proof[[name]] <- file.path(path, token)
  taken <- TRUE
  lock
}

# Acquire one lock with a bounded wait.
#
# Returns a lock handle on success and NULL when the wait expires, so a caller
# can tell "acquired" from "busy" without catching a condition. The wait is
# bounded by `timeout`, measured on the injectable clock and by the time spent
# asleep, because a clock that is set back meanwhile would stretch the wait. A
# stale artifact is reclaimed at most once per call, and one that is still there
# at the end is an error. The lock folder is checked after the first failure,
# and again whenever the create failed although nobody holds the lock: where no
# lock can be created at all, an error says why.
psl_lock_acquire <- function(name, timeout = psl_lock_timeout()) {
  psl_lock_guard_order(name)
  psl_dir_create_problem(psl_lock_dir())
  path <- psl_lock_path(name)
  deadline <- as.numeric(psl_now()) + as.numeric(timeout)
  reclaimed <- FALSE
  slept <- 0
  repeat {
    lock <- psl_lock_try_take(name, path)
    if (!is.null(lock)) {
      return(lock)
    }
    if (!reclaimed || !file.exists(path)) {
      psl_lock_require_dir()
    }
    if (!reclaimed) {
      reclaimed <- TRUE
      if (psl_lock_reclaim_stale(path)) {
        next
      }
    }
    if (as.numeric(psl_now()) >= deadline || slept >= timeout) {
      psl_lock_refuse_stuck(path)
      return(NULL)
    }
    psl_lock_sleep(psl_lock_retry_interval())
    slept <- slept + psl_lock_retry_interval()
  }
}

# Release a lock this process holds. A lock that another session took over is
# only dropped from the in-process registry: the folder is not ours any more.
psl_lock_release <- function(lock) {
  if (!inherits(lock, "psl_lock")) {
    stop("`lock` must be a lock handle from psl_lock_acquire().", call. = FALSE)
  }
  psl_lock_remove(lock$path, lock$token)
  held <- psl_lock_state$held
  last <- utils::tail(which(held == lock$name), 1L)
  if (length(last)) {
    psl_lock_state$held <- held[-last]
  }
  invisible(lock$name)
}

# Evaluate `expr` while holding `name`.
#
# `on_busy = "error"` signals the classed busy condition when the bounded wait
# expires; `on_busy = "null"` returns NULL instead, for callers that treat
# contention as "someone else is already doing this work".
psl_with_lock <- function(
  name,
  expr,
  timeout = psl_lock_timeout(),
  on_busy = c("error", "null")
) {
  on_busy <- match.arg(on_busy)
  lock <- psl_lock_acquire(name, timeout = timeout)
  if (is.null(lock)) {
    if (identical(on_busy, "error")) {
      stop(psl_lock_busy_condition(name, timeout))
    }
    return(NULL)
  }
  on.exit(psl_lock_release(lock), add = TRUE)
  force(expr)
}

# Hold one source's lock across its whole refresh, including network work.
psl_with_source_lock <- function(
  normalized_url,
  expr,
  timeout = psl_lock_timeout(),
  on_busy = c("error", "null")
) {
  psl_with_lock(
    psl_source_lock_name(normalized_url),
    expr,
    timeout = timeout,
    on_busy = match.arg(on_busy)
  )
}

# Hold the publish lock for a short publication, compaction, or pruning phase.
# Never make a network request in here.
psl_with_publish_lock <- function(
  expr,
  timeout = psl_lock_timeout(),
  on_busy = c("error", "null")
) {
  psl_with_lock(
    psl_publish_lock_name,
    expr,
    timeout = timeout,
    on_busy = match.arg(on_busy)
  )
}
