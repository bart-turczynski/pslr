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
# functions fail on such input under a UTF-8 ctype. Valid UTF-8 and NA pass
# through unchanged. psl_curl_reason() writes bytes in the same `<xx>`
# notation but escapes valid non-ASCII UTF-8 too, which suits a message that
# is only matched against ASCII keywords and never kept (PSLR-mlnfdltl).
psl_escape_invalid_utf8 <- function(x) {
  bad <- !is.na(x) & !validUTF8(x)
  x[bad] <- iconv(x[bad], from = "latin1", to = "ASCII", sub = "byte")
  x
}

# `x` as text that every string function can read: each element whose bytes are
# not valid in the encoding it is marked with becomes `NA`, and one marked
# "bytes" is read as UTF-8.
#
# The bytes are checked as they are, never after enc2utf8(): R 4.1 writes a byte
# it cannot translate as "<ff>" (in a C session every R does), so the result is
# always valid. substring() then stops on the text itself, and its error quotes
# the rest of it (#24).
#
# R reads text marked Latin-1 as Windows-1252, where five bytes have no
# character. Unmarked text is valid when it is UTF-8 or, in a session of
# another encoding, valid in that one. nchar() is `NA` for text that a
# multibyte session cannot read, whatever the R version.
psl_readable_text <- function(x) {
  bytes <- Encoding(x) == "bytes"
  Encoding(x[bytes]) <- "UTF-8"
  encoding <- Encoding(x)
  valid <- validUTF8(x)
  native <- !valid & encoding == "unknown"
  valid[native] <- !is.na(iconv(x[native], from = "", to = "UTF-8"))
  latin1 <- encoding == "latin1"
  undefined <- as.raw(c(0x81, 0x8d, 0x8f, 0x90, 0x9d))
  valid[latin1] <- vapply(
    x[latin1],
    \(s) !any(charToRaw(s) %in% undefined),
    logical(1)
  )
  valid <- valid & !is.na(nchar(x, allowNA = TRUE))
  x[!valid] <- NA_character_
  x
}
