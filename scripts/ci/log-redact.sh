#!/usr/bin/env bash
#
# log-redact.sh — sourced by the CI scripts that print an installer's output
# or the app's log. redact copies stdin to stdout with every setup token
# (XXXX-XXXX-XXXX-XXXX, scripts/setup-token.sh) replaced by <setup token>.

redact() { sed -E 's/[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}/<setup token>/g'; }
