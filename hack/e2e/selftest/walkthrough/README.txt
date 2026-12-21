Made-up casts for hack/record-walkthrough.sh --scan (asciicast v3: a header, then [interval, "o", text] events).
  clean.cast        passes.
  banned-word.cast  fails: the banned word.
  acme-email.cast   fails with TLM_ACME_EMAIL=nobody@example.invalid, and the report must not show the address.
  real-domain.cast  passes only with TLM_ROOT_DOMAIN=tenants.example.test.
  stray-error.cast  fails: stray error output (a grep "No such file or directory" line with a /tmp/tmp. path); the report names "stray error output".
