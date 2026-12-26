# Locale-independent ASCII lowercase. Base R's tolower() follows the session's
# LC_CTYPE, and under a Turkish or Azeri locale on glibc it maps "I" to the
# dotless "ı": the section marker "ICANN" became "ıcann" and the bundled list
# failed to load. Every string pslr lowercases (section names, hex digests,
# header field names, URL schemes and hosts) is ASCII by definition, so only
# A-Z are mapped and anything else passes through unchanged (PSLR-yomylzid).
#
# Strings that are valid UTF-8 go through one vectorized chartr(), which
# assumes a UTF-8 or single-byte session (in a non-UTF-8 multibyte session
# such as Shift-JIS it can still fail on non-ASCII text). The rest are mapped
# byte by byte: parsed PSL directives and freshness-schema values can hold
# bytes that are not valid UTF-8, and chartr() fails on them with "invalid
# input multibyte string". Every byte of a non-ASCII UTF-8 or Latin-1
# character is 0x80 or above, so rewriting the bytes of A-Z alone leaves every
# other character intact, and a byte-mapped result keeps its input's declared
# encoding (PSLR-mlnfdltl).
psl_ascii_lower <- function(x) {
  if (!is.character(x)) {
    x <- as.character(x)
  }
  fast <- validUTF8(x) & Encoding(x) != "bytes"
  x[fast] <- chartr(
    paste(LETTERS, collapse = ""),
    paste(letters, collapse = ""),
    x[fast]
  )
  slow <- !fast & !is.na(x)
  x[slow] <- vapply(x[slow], psl_ascii_lower_one, character(1))
  x
}

psl_ascii_lower_one <- function(s) {
  bytes <- as.integer(charToRaw(s))
  upper <- bytes >= 65L & bytes <= 90L
  bytes[upper] <- bytes[upper] + 32L
  out <- rawToChar(as.raw(bytes))
  Encoding(out) <- Encoding(s)
  out
}

# `x` with each element that is not valid UTF-8 reduced to ASCII, every byte
# at or above 0x80 written as `<xx>`. The bytes are read as Latin-1, where each
# one is a character, so the result is the same whatever the session's
# encoding. Header bytes come from the server, and trimws() and the regex
# functions fail on such input under a UTF-8 ctype. Valid UTF-8 and NA keep
# their bytes, and unmarked UTF-8 gets its mark, because the same functions
# fail on it under an EUC-JP ctype. psl_curl_reason() writes bytes in the same
# `<xx>` notation but escapes valid non-ASCII UTF-8 too, which suits a message
# that is only matched against ASCII keywords and never kept (PSLR-mlnfdltl).
psl_escape_invalid_utf8 <- function(x) {
  bad <- !is.na(x) & !validUTF8(x)
  x[bad] <- iconv(x[bad], from = "latin1", to = "ASCII", sub = "byte")
  unmarked <- Encoding(x) == "unknown"
  Encoding(x[unmarked]) <- "UTF-8"
  x
}

# Does R drop the top bit of an unmarked byte above 0x7f in this session?
#
# In a C session, Windows does not refuse such a byte: iconv() and enc2utf8()
# drop its top bit, so the host "b\xb1.de" became "b1.de", another valid one,
# and iconv() stops on 0x80 with "embedded nul in string" (#27). The US-ASCII
# code page 20127 does the same under another locale name, so one byte is tried:
# 0xb1 becomes "1" there, and in every other session a character that is not
# ASCII, or `NA`.
psl_drops_top_bit <- function() {
  probe <- iconv(rawToChar(as.raw(0xb1)), from = "", to = "UTF-8")
  identical(probe, "1")
}

# Unmarked text that is not UTF-8, read in the session's own encoding and
# translated to UTF-8; `NA` where it is no text in that encoding. Each element
# must hold a byte above 0x7f, which is no text where R drops its top bit.
#
# In a Latin-1 session, it is read as Windows-1252, which is how R reads text
# marked Latin-1 and, since 4.3, how enc2utf8() reads unmarked text there. On
# Linux and macOS, iconv() from "" reads the bytes 80 to 9f as control
# characters instead, so "\x9a", an "\u0161" to R, made a host invalid (#27).
psl_native_to_utf8 <- function(x) {
  if (psl_drops_top_bit()) {
    return(rep(NA_character_, length(x)))
  }
  session <- if (l10n_info()[["Latin-1"]]) "CP1252" else ""
  iconv(x, from = session, to = "UTF-8")
}

# `x` as UTF-8 text that every string function can read: each element whose
# bytes are not valid in the encoding it is marked with becomes `NA`, and one
# marked "bytes" is read as UTF-8. The result is marked, because an unmarked
# UTF-8 string is translated once more by enc2utf8(), or beside a marked one,
# and in a C session that changes it.
#
# The bytes are checked as they are, never after enc2utf8(): R 4.1 writes a byte
# it cannot translate as "<ff>" (in a C session every R does, except on
# Windows), so the result is always valid. substring() then stops on the text
# itself, and its error quotes the rest of it (#24).
#
# R reads text marked Latin-1 as Windows-1252, where five bytes have no
# character. Unmarked text is valid when it is UTF-8 or, in a session of
# another encoding, valid in that one. Only text in the session's encoding is
# also checked with nchar(), which is `NA` for most of what a multibyte session
# cannot read: an EUC-JP session cannot read unmarked UTF-8 either.
psl_readable_text <- function(x) {
  bytes <- Encoding(x) == "bytes"
  Encoding(x[bytes]) <- "UTF-8"
  encoding <- Encoding(x)
  valid <- validUTF8(x)
  latin1 <- encoding == "latin1"
  undefined <- as.raw(c(0x81, 0x8d, 0x8f, 0x90, 0x9d))
  valid[latin1] <- vapply(
    x[latin1],
    \(s) !any(charToRaw(s) %in% undefined),
    logical(1)
  )
  native <- !valid & encoding == "unknown"
  valid[native] <- !is.na(nchar(x[native], allowNA = TRUE))
  x[native] <- psl_native_to_utf8(x[native])
  Encoding(x[!latin1]) <- "UTF-8"
  x[!valid] <- NA_character_
  enc2utf8(x)
}
