#!/usr/bin/env bash
# Every check of the SDK: generated files, reference pages, RuboCop, RBS, the tests (the docs
# included).
#   tools/check.sh          on the current Ruby
#   tools/check.sh --all    on Ruby 3.3, 3.4 and 4.0 (rbenv)
set -euo pipefail
cd "$(dirname "$0")/.."
if command -v rbenv >/dev/null 2>&1 || [ -d "$HOME/.rbenv" ]; then
  export PATH="$HOME/.rbenv/bin:$PATH"
  eval "$(rbenv init - bash)"
fi
echo "== generated files"
bundle exec ruby tools/generate.rb --check
echo "== reference pages"
bundle exec ruby tools/genref.rb --check
echo "== rubocop"
bundle exec rubocop --format quiet
echo "== rbs"
bundle exec rbs -I sig validate
run_tests() {
  echo "== tests on Ruby $(ruby -e 'print RUBY_VERSION')"
  # One run: its summary, any failure or warning, and its exit status.
  local out status=0
  out=$(bundle exec rake test 2>&1) || status=$?
  echo "$out" | grep -v '^\.*$' | grep -E "runs,|Error|Failure|warning|seed" || true
  [ "$status" -eq 0 ] || { echo "$out" | tail -40; return "$status"; }
}
if [ "${1:-}" = "--all" ]; then
  for v in 3.3.14 3.4.13 4.0.10; do RBENV_VERSION=$v run_tests; done
else
  run_tests
fi
echo "All checks passed."
