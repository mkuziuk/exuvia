#!/bin/zsh

# Repository-scoped Keychain helpers. Callers receive the value only on
# stdout so it can be connected directly to a trusted consumer's stdin.

repo_secret_identity() {
  local repo=${1:A} origin common
  origin=$(git -C "$repo" remote get-url origin 2>/dev/null || true)
  if [[ -n "$origin" ]]; then
    print -rn -- "$origin" | /usr/bin/perl -pe '
      chomp;
      s{^[A-Za-z][A-Za-z0-9+.-]*://}{};
      s{^[^/@]+@}{};
      s{^([^/:]+):}{$1/};
      s{\.git/?$}{};
      s{/+$}{};
    '
    return
  fi
  common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  [[ -n "$common" ]] || common=$repo
  [[ "$common" == /* ]] || common="$repo/$common"
  print -rn -- "${common:A}"
}

repo_secret_scope() {
  repo_secret_identity "$1" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print substr($1,1,24)}'
}

repo_secret_service() {
  print -r -- "com.maclab.secret.$(repo_secret_scope "$1")"
}

validate_secret_stream() {
  /usr/bin/perl -MEncode=decode,FB_CROAK -0777 -e '
    my $value = <STDIN>;
    exit 65 unless defined $value;
    $value =~ s/\n\z//;
    exit 65 if length($value) < 1 || length($value) > 4096;
    exit 65 if $value =~ /[\r\n]/ || index($value, "\0") >= 0;
    my $validation_copy = $value;
    eval { decode("UTF-8", $validation_copy, FB_CROAK); 1 } or exit 65;
    print $value, "\n";
  '
}

keychain_secret_stream() {
  local repo=$1 name=$2 service
  service=$(repo_secret_service "$repo")
  keychain_secret_stream_for_service "$service" "$name"
}

keychain_secret_stream_for_service() {
  local service=$1 name=$2
  "$MACLAB_SECURITY_BIN" find-generic-password -w -s "$service" -a "$name" 2>/dev/null | validate_secret_stream
}
